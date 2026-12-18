import SwiftUI

struct HostingForm: View {
    @State var request: HostingRequest
    let server: Server
    let data: HostingResponse?
    let connection: SSHConnection
    @Binding var changing: Bool
    let completed: (HostingResponse) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var hasSubmitted = false
    @State private var sources: [Source] = []
    @State private var loadingSources = false
    @State private var sourceID = ""
    @State private var wwwCheck = WWWCheck.loading

    private enum WWWCheck { case loading, covered, failed(String) }

    private struct Source: Identifiable {
        let name: String
        let path: String
        var id: String { name + "\n" + path }
        var label: String { path.isEmpty ? name : name + "  ·  " + path }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 12) {
                Image(systemName: "slider.horizontal.3")
                    .font(.title2).foregroundStyle(DashboardColors(scheme).marker)
                    .frame(width: 39, height: 39)
                    .background(DashboardColors(scheme).selection, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(request.title).font(.title2.weight(.semibold))
                    Text(server.name + "  ·  " + server.endpoint)
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    if ![.createDatabase, .createSite].contains(request.action) && !choosingSource {
                        Text(request.name).font(.headline.monospaced()).textSelection(.enabled)
                    }
                    if let tlsSite, !tlsSite.aliases.isEmpty {
                        Text("Псевдонимы · " + tlsSite.aliases.joined(separator: ", "))
                            .font(.callout).textSelection(.enabled)
                    }
                    if !request.previous.isEmpty {
                        Text("Текущий сертификат · " + request.previous).font(.callout).foregroundStyle(.secondary)
                    }
                    fields
                }
                .textFieldStyle(.roundedBorder)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(3)
                .disabled(changing || hasSubmitted)
            }
            .frame(maxHeight: [.createSite, .editSite, .attach, .issue].contains(request.action) ? 256 : 200)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.red).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if changing { ProgressView("Выполняется…").controlSize(.small) }
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(buttonTitle, action: submit)
                    .buttonStyle(.borderedProminent)
                    .disabled(!valid || hasSubmitted)
            }
            .disabled(changing)
        }
        .frame(width: 465)
        .padding(22)
        .interactiveDismissDisabled(changing)
        .onDisappear { request.password = "" }
        .task(id: request.kind) {
            guard choosingSource else { return }
            await loadSources()
        }
        .task(id: secureWWWTarget?.id) {
            wwwCheck = .loading
            guard let site = secureWWWTarget else { return }
            do {
                let ssl = try await connection.manage(.init(action: .certificates))
                try Task.checkCancellation()
                if let issue = ssl.wwwCertificateProblem(for: site) {
                    wwwCheck = .failed(issue)
                } else {
                    wwwCheck = .covered
                }
            } catch {
                if !Task.isCancelled { wwwCheck = .failed(error.localizedDescription) }
            }
        }
    }

    private var tlsSite: HostingResponse.Site? {
        guard [.attach, .issue, .renew, .detach].contains(request.action) else { return nil }
        return data?.sslSites.first { $0.name == request.name }
    }

    private var secureWWWTarget: HostingResponse.Site? {
        guard request.action == .editSite, request.www, request.allowsWWW else { return nil }
        return data?.sites?.first { $0.managed && $0.name == request.name && $0.tls && !$0.hasWWW }
    }

    private var valid: Bool {
        switch request.action {
        case .createSite, .editSite:
            guard data?.readOnly == false, !request.domain.isEmpty, data?.siteConflict(request) == nil else { return false }
            guard secureWWWTarget != nil else { return true }
            if case .covered = wwwCheck { return true }
            return false
        case .createDatabase: return !request.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .grant: return !request.user.isEmpty && request.password.count >= 12
        case .issue:
            guard let tlsSite, data?.canIssue(for: tlsSite) == true else { return false }
            return request.terms && request.email.contains("@")
        case .renew:
            guard let tlsSite else { return false }
            return data?.renewalCertificate(for: tlsSite)?.id == request.certificateID
        case .restore: return request.kind == "site" || !request.target.isEmpty
        case .attach: return matchingCertificates.contains { $0.id == request.certificateID }
        case .backup: return !choosingSource || (!loadingSources && sources.contains { $0.id == sourceID })
        default: return true
        }
    }

    private var matchingCertificates: [HostingResponse.Certificate] {
        (data?.choices(for: request.name) ?? []).filter { $0.name != request.previous }
    }

    private var buttonTitle: String {
        switch request.action {
        case .editSite: "Сохранить"
        case .control: ["stop": "Остановить", "restart": "Перезапустить", "start": "Запустить"][request.verb] ?? "Перечитать"
        case .restore: "Восстановить отдельно"
        case .grant: "Создать и выдать доступ"
        default: request.title
        }
    }

    @ViewBuilder private var fields: some View {
        switch request.action {
        case .createSite, .editSite:
            siteSettings
        case .createDatabase:
            TextField("Имя базы MySQL / MariaDB", text: $request.name)
            Text("Латинские буквы, цифры и знак подчёркивания, до 64 символов. Кодировка utf8mb4.")
        case .grant:
            TextField("Новый пользователь", text: $request.user)
            SecureField("Пароль от 12 символов", text: $request.password)
            Text("12–128 печатных ASCII-символов без пробелов, одинарной кавычки и обратной косой черты. Сохраните пароль у себя до отправки.")
            Text("Новая учётная запись получит все права на выбранную базу с localhost.")
        case .control:
            Text("Команда относится ко всей службе. Остановка или перезапуск может прервать работу зависящих от неё сайтов.")
        case .issue:
            TextField("Электронная почта администратора", text: $request.email)
            Text("Certbot передаст все указанные имена сайта и почту в Let’s Encrypt. Для каждого имени нужны записи DNS и доступ с интернета на порт 80. После выпуска включится перенаправление на HTTPS.")
            Link("Условия Let’s Encrypt", destination: URL(string: "https://letsencrypt.org/repository/")!)
            Toggle("Принимаю условия Let’s Encrypt", isOn: $request.terms)
        case .attach:
            Picker("Сертификат", selection: $request.certificateID) {
                ForEach(matchingCertificates) { cert in Text(cert.name).tag(cert.id) }
            }
            if let selected = matchingCertificates.first(where: { $0.id == request.certificateID }) {
                Text(selected.period).font(.callout)
                Text("Имена в сертификате · " + selected.domains.joined(separator: ", ")).font(.callout)
                Text("SHA-256 · " + selected.id).font(.caption.monospaced()).textSelection(.enabled)
            }
            Text("Проверим все имена сайта, срок и конфигурацию Nginx. HTTP будет перенаправлен на HTTPS.")
        case .detach:
            Text("Сайт перейдёт на HTTP. Сертификат и ключ сохранятся на сервере.")
        case .renew:
            Text("Certbot проверит срок и при необходимости запросит новый сертификат для имён сайта.")
            Text(request.previous.isEmpty
                ? "HTTPS останется отключённым. После продления сертификат можно подключить отдельно."
                : "Nginx перечитает файлы сайта. Результат покажет, изменился ли сертификат.")
            Text("SHA-256 · " + request.certificateID).font(.caption.monospaced()).textSelection(.enabled)
        case .backup:
            if choosingSource {
                Picker("Состав", selection: $request.kind) {
                    Text("Файлы сайта").tag("site")
                    Text("MySQL / MariaDB").tag("database")
                    Text("PostgreSQL").tag("postgres")
                }
                .pickerStyle(.segmented)
                .disabled(loadingSources)
                if loadingSources {
                    ProgressView().controlSize(.small)
                } else if sources.isEmpty {
                    Text("Доступных источников нет.").foregroundStyle(.secondary)
                } else {
                    Picker("Источник", selection: $sourceID) {
                        ForEach(sources) { item in Text(item.label).tag(item.id) }
                    }
                }
            } else if request.kind == "site" {
                Text(request.target).font(.caption.monospaced()).textSelection(.enabled)
            }
            if request.kind == "site" {
                Text("Сохраним публичную папку сайта, владельцев, группы, права и время изменения файлов.")
            } else if request.kind == "postgres" {
                Text("Для PostgreSQL сохраним дамп базы. При восстановлении владельцы и разрешения исходной базы не переносятся.")
            } else {
                Text("В дамп войдут структура и данные таблиц MySQL / MariaDB. Триггеры, процедуры и события исключены.")
            }
            Text("Копия и SHA-256 останутся в /var/backups/serverboshqaruvi. Скачать их можно в разделе «Бэкапы» через «Файлы».")
        case .restore:
            if request.kind == "database" || request.kind == "postgres" {
                TextField(request.kind == "postgres" ? "Имя новой базы PostgreSQL" : "Имя новой базы MySQL / MariaDB", text: $request.target)
                Text("Проверим SHA-256 и импортируем дамп в новую базу. Выберите свободное имя.")
            } else {
                let backup = data?.backups?.first(where: { $0.name == request.name })
                if let backup { Text(backup.source).font(.headline).textSelection(.enabled) }
                Text("После проверки SHA-256 файлы будут извлечены в отдельную папку на сервере. Рабочий сайт останется без изменений.")
                if backup?.hasMetadata == true {
                    Text("Проверим учётные записи, восстановим владельцев, группы, права и время изменения.")
                } else {
                    Label("Старая копия. Точное восстановление прав, владельцев и времени изменения недоступно.",
                          systemImage: "info.circle").foregroundStyle(DashboardColors(scheme).secondary)
                }
            }
        default: EmptyView()
        }
    }

    @ViewBuilder private var siteSettings: some View {
        if request.action == .createSite {
            TextField("Домен, например example.com", text: $request.name)
            Text("Nginx будет принимать запросы на порту 80. Укажите в DNS адрес сервера для каждого имени сайта.")
                .font(.callout).foregroundStyle(DashboardColors(scheme).secondary)
        } else {
            Toggle("Сайт включён", isOn: $request.active)
            if !request.active {
                Text("Приостановленный сайт отвечает кодом 503. Файлы сохраняются.")
                    .font(.callout).foregroundStyle(DashboardColors(scheme).secondary)
            }
        }
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Дополнительный адрес www", isOn: $request.www)
                .disabled(!request.www && !request.allowsWWW)
            if request.www && !request.domain.isEmpty {
                Text(request.wwwDomain).font(.callout.monospaced()).textSelection(.enabled)
            }
            if let issue = data?.siteConflict(request) {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(DashboardColors(scheme).error)
            } else if !request.allowsWWW {
                Text("Для www нужен основной домен без www. Вместе с префиксом допустимо до 253 символов.")
                    .foregroundStyle(DashboardColors(scheme).secondary)
            } else if secureWWWTarget != nil {
                switch wwwCheck {
                case .loading: ProgressView("Сверяю имена в сертификате…").controlSize(.small)
                case .covered: Label("Сертификат покрывает оба имени.", systemImage: "checkmark.circle")
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(DashboardColors(scheme).error)
                }
            }
        }
        Picker("Обработка запросов", selection: $request.mode) {
            Text("Статический сайт").tag("")
            ForEach(data?.modes ?? [], id: \.self) { version in Text("PHP-FPM " + version).tag(version) }
        }
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Маршруты одностраничного приложения (SPA)", isOn: $request.spa)
                .disabled(!request.mode.isEmpty)
            Text(request.mode.isEmpty
                ? "В режиме SPA вложенные маршруты откроют index.html. Отсутствующие файлы с расширением вернут 404."
                : "Режим SPA доступен для статического сайта.")
                .font(.callout).foregroundStyle(DashboardColors(scheme).secondary)
        }
        Text("После проверки конфигурации Nginx перечитает настройки.")
            .font(.callout).foregroundStyle(DashboardColors(scheme).secondary)
    }

    private var choosingSource: Bool { request.action == .backup && request.name.isEmpty }

    private func loadSources() async {
        loadingSources = true
        defer { loadingSources = false }
        sources = []
        sourceID = ""
        error = nil
        do {
            let sites = request.kind == "site"
            let dbAction: HostingRequest.Action = request.kind == "postgres" ? .postgresDatabases : .databases
            let response = try await connection.manage(.init(action: sites ? .sites : dbAction))
            try Task.checkCancellation()
            if sites && response.readOnly == false {
                for site in response.sites ?? [] where site.path.hasPrefix("/var/www/") || site.path.hasPrefix("/srv/www/") {
                    let source = Source(name: site.name, path: site.path)
                    if !sources.contains(where: { $0.id == source.id }) { sources.append(source) }
                }
            } else if !sites {
                sources = (response.databases ?? []).filter { $0.actionable != false }.map { Source(name: $0.name, path: "") }
            }
            sourceID = sources.first?.id ?? ""
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func submit() {
        guard valid, !changing, !hasSubmitted else { return }
        changing = true
        error = nil
        request.name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        var submitted = request
        if request.action == .attach {
            submitted.certificate = matchingCertificates.first { $0.id == request.certificateID }?.name ?? ""
        }
        if choosingSource, let source = sources.first(where: { $0.id == sourceID }) {
            submitted.name = source.name
            submitted.target = source.path
        }
        Task {
            defer { changing = false }
            do {
                let response = try await connection.manage(submitted)
                hasSubmitted = true
                completed(response)
                dismiss()
            } catch {
                self.error = error.localizedDescription
                if error is SSHFailure {
                    self.error = "Нет подтверждения результата. Закройте форму и обновите список перед повтором."
                    hasSubmitted = true
                }
            }
        }
    }
}
