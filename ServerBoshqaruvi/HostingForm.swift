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

    private struct Source: Identifiable {
        let name: String
        let path: String
        var id: String { name + "\n" + path }
        var label: String { path.isEmpty ? name : name + "  ·  " + path }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 12) {
                Image(systemName: request.isp ? "server.rack" : "slider.horizontal.3")
                    .font(.title2).foregroundStyle(DashboardColors(scheme).marker)
                    .frame(width: 39, height: 39)
                    .background(DashboardColors(scheme).selection, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(request.title).font(.title2.weight(.semibold))
                    Text(request.isp ? "ispmanager · " + request.owner : server.name)
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Label(server.name + "  ·  " + server.endpoint, systemImage: "server.rack")
                .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    if ![.createDatabase, .createSite].contains(request.action) && !choosingSource {
                        Text(request.name).font(.headline.monospaced()).textSelection(.enabled)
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
            .frame(maxHeight: 200)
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
    }

    private var valid: Bool {
        switch request.action {
        case .createSite, .createDatabase: !request.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!request.isp || !request.owner.isEmpty)
        case .grant: !request.user.isEmpty && request.password.count >= 12
        case .issue: request.terms && request.email.contains("@")
        case .restore: request.kind == "site" || !request.target.isEmpty
        case .attach: matchingCertificates.contains { $0.id == request.certificateID }
        case .backup: !choosingSource || (!loadingSources && sources.contains { $0.id == sourceID })
        default: true
        }
    }

    private var matchingCertificates: [HostingResponse.Certificate] {
        (data?.choices(for: request.name, owner: request.owner) ?? []).filter { $0.name != request.previous }
    }

    private var buttonTitle: String {
        switch request.action {
        case .editSite: request.isp ? request.title : "Сохранить"
        case .control: ["stop": "Остановить", "restart": "Перезапустить", "start": "Запустить"][request.verb] ?? "Перечитать"
        case .restore: "Восстановить отдельно"
        case .grant: "Создать и выдать доступ"
        default: request.title
        }
    }

    @ViewBuilder private var fields: some View {
        switch request.action {
        case .createSite, .editSite:
            if request.action == .createSite {
                TextField("Домен, например example.com", text: $request.name)
            }
            if request.isp {
                if request.action == .createSite {
                    Picker("Владелец", selection: $request.owner) {
                        ForEach(data?.owners ?? [], id: \.self) { Text($0).tag($0) }
                    }
                    Text("ispmanager создаст статический сайт в папке www выбранного владельца. PHP, SSL и база данных не подключаются.")
                } else {
                    Text(request.active ? "Панель возобновит публикацию сайта." : "Сайт перестанет отвечать посетителям. Файлы останутся на сервере.")
                }
            } else {
                if request.action == .createSite {
                    Text("Nginx создаст виртуальный хост на порту 80 и стартовую страницу. Укажите в DNS адрес этого сервера.")
                } else {
                    Toggle("Сайт включён", isOn: $request.active)
                    Text("Приостановленный сайт отвечает кодом 503. Файлы сохраняются.")
                }
                Picker("Обработка запросов", selection: $request.mode) {
                    Text("Статический сайт").tag("")
                    ForEach(data?.modes ?? [], id: \.self) { version in Text("PHP-FPM " + version).tag(version) }
                }
                Text("После проверки конфигурации Nginx перечитает настройки.").foregroundStyle(.secondary)
            }
        case .createDatabase:
            TextField("Имя базы MySQL", text: $request.name)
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
            Text(request.isp ? "ispmanager передаст основной домен и почту в Let’s Encrypt. После успешной проверки домена панель подключит сертификат. Для HTTP-01 нужен доступ извне на порт 80." : "Certbot передаст домен и почту в Let’s Encrypt. Для HTTP-01 нужны верные записи DNS и доступ с интернета на порт 80. После выпуска включится перенаправление на HTTPS.")
            Link("Условия Let’s Encrypt", destination: URL(string: "https://letsencrypt.org/repository/")!)
            Toggle("Принимаю условия Let’s Encrypt", isOn: $request.terms)
        case .attach:
            Picker("Сертификат", selection: $request.certificateID) {
                ForEach(matchingCertificates) { cert in Text(cert.name).tag(cert.id) }
            }
            if let selected = matchingCertificates.first(where: { $0.id == request.certificateID }) {
                Text(selected.period).font(.callout)
                Text("SHA-256 · " + selected.id).font(.caption.monospaced()).textSelection(.enabled)
            }
            Text(request.isp ? "Панель изменит привязку для выбранного сайта. Проверьте, что сертификат покрывает нужные псевдонимы." : "Проверим имя домена, срок и конфигурацию Nginx. HTTP будет перенаправлен на HTTPS.")
        case .detach:
            Text("Сайт перейдёт на HTTP. Сертификат и ключ сохранятся на сервере.")
        case .renew:
            Text(request.isp ? "Панель принудительно запросит продление в Let’s Encrypt. У центра сертификации есть лимиты на выпуск. Это затронет все сайты с этим сертификатом." : "Certbot проверит, требуется ли продление, и при необходимости запросит сертификат. Nginx перечитает файлы.")
        case .backup:
            if choosingSource {
                Picker("Состав", selection: $request.kind) {
                    Text("Файлы сайта").tag("site")
                    Text("База MySQL").tag("database")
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
            Text(request.kind == "site" ? "В архив войдут файлы публичной папки сайта." : "В дамп войдут структура и данные таблиц MySQL. Триггеры, процедуры и события исключены.")
            Text("Копия и SHA-256 останутся в /var/backups/serverboshqaruvi. Скачать их можно в разделе «Бэкапы» через «Файлы».")
        case .restore:
            if request.kind == "database" {
                TextField("Имя новой базы MySQL", text: $request.target)
                Text("Проверим SHA-256 и импортируем дамп в новую базу. Выберите свободное имя.")
            } else {
                Text("Проверим SHA-256 и распакуем файлы в отдельную закрытую папку на сервере. Её можно открыть через SFTP.")
            }
        default: EmptyView()
        }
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
            let response = try await connection.manage(.init(action: sites ? .sites : .databases))
            try Task.checkCancellation()
            if sites && response.readOnly == false && response.isp != true {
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
                if (error as? HostingError)?.unconfirmed == true {
                    hasSubmitted = true
                } else if error is SSHFailure {
                    self.error = "Нет подтверждения результата. Закройте форму и обновите список перед повтором."
                    hasSubmitted = true
                }
            }
        }
    }
}
