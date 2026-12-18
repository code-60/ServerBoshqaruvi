import SwiftUI

struct HostingView: View {
    let page: HostingRequest.Action
    let server: Server
    let connection: SSHConnection
    let filesBusy: Bool
    @Binding var changing: Bool
    let openFiles: (String) -> Void
    let navigate: (HostingRequest.Action) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var data: HostingResponse?
    @State private var form: HostingRequest?
    @State private var loading = false
    @State private var error: String?
    @State private var result: String?
    @State private var folder: String?
    @State private var detail: Detail?
    @State private var query = ""

    private struct Detail: Identifiable {
        let id: String
        let text: String
    }

    private var colors: DashboardColors { DashboardColors(scheme) }
    private var blocked: Bool { loading || changing }
    private var title: String { HostingRequest(action: page).title }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(title).font(.system(size: 29, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if blocked { ProgressView().controlSize(.small) }
                Button("Обновить", systemImage: "arrow.clockwise") {
                    Task { await refresh() }
                }
                .labelStyle(.iconOnly).help("Обновить").buttonStyle(DashboardActionStyle(colors: colors))
                if (page == .sites && data?.readOnly == false) || page == .databases {
                    let newItem = HostingRequest(action: page == .sites ? .createSite : .createDatabase)
                    Button(newItem.title, systemImage: "plus") { form = newItem }
                        .buttonStyle(DashboardActionStyle(colors: colors, prominent: true))
                        .disabled(data == nil || data?.warning?.isEmpty == false)
                }
                if page == .backups {
                    Button("Создать копию", systemImage: "plus") {
                        form = HostingRequest(action: .backup, kind: "site")
                    }
                    .buttonStyle(DashboardActionStyle(colors: colors, prominent: true))
                }
            }
            .disabled(blocked)
            if let error { notice(error, icon: "exclamationmark.triangle", color: colors.error) }
            if let result {
                HStack {
                    notice(result, icon: "checkmark.circle", color: colors.success)
                    if let folder { fileButton(folder) }
                }
            }
            if let warning = data?.warning, !warning.isEmpty {
                notice(warning, icon: "info.circle", color: colors.secondary)
            }
            if let data {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        switch page {
                        case .sites: sites(data)
                        case .databases: databases(data)
                        case .certificates: certificates(data)
                        case .services: services(data)
                        case .backups: backups(data)
                        default: EmptyView()
                        }
                    }
                    .padding(.bottom, 12)
                    .disabled(blocked)
                }
            } else if loading {
                ProgressView("Получаю данные…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await refresh() }
        .sheet(item: $form) { command in
            HostingForm(request: command, server: server, data: data, connection: connection,
                        changing: $changing) { response in
                result = response.message
                folder = response.folder
                Task { await refresh(keepingResult: true) }
            }
        }
        .sheet(item: $detail) { detail in
            VStack(alignment: .leading, spacing: 16) {
                Text(detail.id).font(.title2.bold())
                ScrollView([.horizontal, .vertical]) {
                    Text(detail.text).font(.body.monospaced()).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                HStack {
                    Spacer()
                    Button("Закрыть") { self.detail = nil }.keyboardShortcut(.cancelAction)
                }
            }
            .frame(width: 560, height: 320)
            .padding(24)
        }
    }

    private func refresh(keepingResult: Bool = false) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        error = nil
        if !keepingResult {
            result = nil
            folder = nil
        }
        do {
            data = try await connection.manage(HostingRequest(action: page))
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func read(_ command: HostingRequest) {
        guard !blocked else { return }
        loading = true
        error = nil
        result = nil
        Task {
            defer { loading = false }
            do {
                let answer = try await connection.manage(command)
                if let text = answer.detail {
                    detail = Detail(id: command.title + " · " + command.name, text: text)
                }
                result = answer.message
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    @ViewBuilder private func sites(_ response: HostingResponse) -> some View {
        let all = response.sites ?? []
        let items = all.filter { matches($0.name) || matches($0.path) || $0.aliases.contains(where: matches) }
        filterBar(query.isEmpty ? "Всего сайтов" : "Найдено", count: items.count)
        if let skipped = response.skipped, skipped > 0 {
            notice("Пропущено конфигураций — \(skipped). Список может быть неполным.",
                   icon: "exclamationmark.triangle", color: colors.chartGold)
        }
        if items.isEmpty {
            empty(query.isEmpty ? "Сайты не найдены" : "Нет совпадений", symbol: "globe")
        }
        ForEach(items) { site in
            card(site.name, symbol: "globe", subtitle: site.path.isEmpty ? "Каталог не определён" : site.path) {
                if !site.aliases.isEmpty {
                    Text("Псевдонимы · " + site.aliases.joined(separator: ", "))
                        .font(.callout).foregroundStyle(colors.secondary).textSelection(.enabled)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { siteDetails(site) }.fixedSize()
                    VStack(alignment: .leading, spacing: 7) { siteDetails(site) }
                }
                .font(.callout).foregroundStyle(colors.secondary)
                if response.readOnly == false {
                    HStack {
                        if !site.path.isEmpty { fileButton(site.path) }
                        if site.managed {
                            Button("Настройки", systemImage: "slider.horizontal.3") {
                                form = HostingRequest(action: .editSite, name: site.name, mode: site.mode, active: site.active)
                            }.disabled(response.warning?.isEmpty == false)
                            Button("SSL") { navigate(.certificates) }
                        }
                        if site.path.hasPrefix("/var/www/") || site.path.hasPrefix("/srv/www/") {
                            Button("Бэкап", systemImage: "archivebox") {
                                form = HostingRequest(action: .backup, name: site.name, kind: "site", target: site.path)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func siteDetails(_ site: HostingResponse.Site) -> some View {
        if site.managed {
            state(site.active ? "Включён" : "Приостановлен", on: site.active)
        }
        Text(site.engine)
        Label(site.phpLabel, systemImage: "chevron.left.forwardslash.chevron.right")
            .foregroundStyle(site.mode.isEmpty ? colors.secondary : colors.marker)
        let expired = site.expires.map { $0 <= Date().timeIntervalSince1970 } ?? false
        Label(site.sslLabel, systemImage: site.tls ? "lock.fill" : "lock.open")
            .foregroundStyle(expired ? colors.error : (site.expires == nil ? colors.secondary : colors.success))
    }

    @ViewBuilder private func databases(_ response: HostingResponse) -> some View {
        let all = response.databases ?? []
        let items = all.filter { matches($0.name) }
        filterBar("MySQL · локальный сокет", count: all.count)
        if items.isEmpty { empty("Базы не найдены", symbol: "cylinder") }
        ForEach(items) { db in
            card(db.name, symbol: "cylinder", subtitle: bytes(db.size) + "  ·  Таблиц и представлений " + String(db.count)) {
                HStack {
                    Button("Таблицы", systemImage: "tablecells") { read(.init(action: .tables, name: db.name)) }
                    Button("Пользователь", systemImage: "person.badge.plus") {
                        form = HostingRequest(action: .grant, name: db.name)
                    }
                    Button("Бэкап", systemImage: "archivebox") {
                        form = HostingRequest(action: .backup, name: db.name, kind: "database")
                    }
                }
            }
        }
    }

    @ViewBuilder private func certificates(_ response: HostingResponse) -> some View {
        let sites = (response.sites ?? []).filter(\.managed)
        let certs = response.certificates ?? []
        if response.certbot != true {
            notice("Для выпуска и продления установите Certbot на сервере.", icon: "info.circle", color: colors.secondary)
        }
        if sites.isEmpty {
            Button("Открыть сайты", systemImage: "globe") { navigate(.sites) }
            Text("Подключение HTTPS доступно для сайтов, созданных в приложении.").foregroundStyle(colors.secondary)
        }
        ForEach(sites) { site in
            let enabled = !site.certificate.isEmpty
            let cert = certs.first { $0.name == site.certificate }
            card(site.name, symbol: enabled ? "lock.shield.fill" : "lock.open",
                 subtitle: enabled ? (cert?.validity ?? "Файл сертификата недоступен") : "HTTP") {
                HStack {
                    if enabled {
                        Button("Продлить…") { form = .init(action: .renew, name: site.name) }
                            .disabled(response.certbot != true || site.name != site.certificate)
                        Button("Отключить HTTPS…") { form = .init(action: .detach, name: site.name) }
                    } else {
                        Button("Выпустить Let’s Encrypt…") { form = .init(action: .issue, name: site.name) }
                            .disabled(response.certbot != true)
                    }
                    if !certs.isEmpty {
                        Button("Подключить…") {
                            let match = certs.first { $0.domains.contains(site.name) }
                            form = .init(action: .attach, name: site.name, certificate: match?.name ?? certs[0].name)
                        }
                    }
                }
                .disabled(response.warning?.isEmpty == false)
            }
        }
        if !certs.isEmpty {
            Text("На сервере").font(.headline).padding(.top, 8)
            ForEach(certs) { cert in
                card(cert.name, symbol: "checkmark.seal", subtitle: cert.validity) {
                    Text(cert.domains.joined(separator: ", ")).font(.callout).textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder private func services(_ response: HostingResponse) -> some View {
        let items = response.services ?? []
        if items.isEmpty { empty("Службы веб-стека не обнаружены", symbol: "gearshape.2") }
        ForEach(items) { service in
            let running = service.state == "active"
            let stateName = ["active": "Работает", "inactive": "Остановлена", "failed": "Ошибка запуска"][service.state]
            card(service.name, symbol: "gearshape.2", subtitle: "") {
                state(stateName ?? service.state, on: running)
                HStack {
                    Button(running ? "Остановить…" : "Запустить…") {
                        form = .init(action: .control, name: service.name, verb: running ? "stop" : "start")
                    }
                    if running {
                        Button("Перезапустить…") { form = .init(action: .control, name: service.name, verb: "restart") }
                        if ["nginx", "apache2"].contains(service.name) {
                            Button("Перечитать…") { form = .init(action: .control, name: service.name, verb: "reload") }
                        }
                    }
                    if response.journal == true {
                        Button("Журнал") { read(.init(action: .journal, name: service.name)) }
                    }
                }
            }
        }
    }

    @ViewBuilder private func backups(_ response: HostingResponse) -> some View {
        let items = response.backups ?? []
        if items.isEmpty {
            empty("Резервных копий пока нет", symbol: "archivebox")
            Text("Здесь появятся архивы сайтов и дампы MySQL.").foregroundStyle(colors.secondary)
        }
        ForEach(items) { backup in
            let site = backup.kind == "site"
            card(backup.source, symbol: site ? "globe" : "cylinder",
                 subtitle: (site ? "Файлы сайта" : "MySQL") + "  ·  " + backup.time + "  ·  " + bytes(backup.size)) {
                HStack {
                    fileButton(backup.path)
                    Button("Проверить") { read(.init(action: .verify, name: backup.name)) }
                    Button("Восстановить…") {
                        form = .init(action: .restore, name: backup.name, kind: backup.kind)
                    }
                }
            }
        }
    }

    private func filterBar(_ label: String, count: Int) -> some View {
        HStack {
            Text(label + "  ·  " + String(count)).font(.callout.weight(.medium))
            Spacer()
            TextField("Поиск", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 190)
        }
        .foregroundStyle(colors.secondary)
    }

    private func matches(_ text: String) -> Bool {
        query.isEmpty || text.localizedStandardContains(query)
    }

    private func fileButton(_ path: String) -> some View {
        Button("Файлы", systemImage: "folder") { openFiles(path) }
            .help(path).disabled(filesBusy)
    }

    private func empty(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol).font(.title3.weight(.medium))
            .foregroundStyle(colors.secondary).padding(.vertical, 24)
    }

    private func notice(_ text: String, icon: String, color: Color) -> some View {
        Label(text, systemImage: icon).foregroundStyle(color).font(.callout).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .binary)
    }

    private func state(_ label: String, on: Bool) -> some View {
        HStack(spacing: 6) {
            Circle().fill(on ? colors.success : colors.secondary).frame(width: 6, height: 6)
            Text(label).foregroundStyle(on ? colors.success : colors.secondary)
        }.font(.caption.weight(.medium))
    }

    private func card<Content: View>(_ title: String, symbol: String, subtitle: String,
                                     @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 13) {
            Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                .foregroundStyle(colors.marker)
                .frame(width: 36, height: 36)
                .background(colors.selection, in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 9) {
                Text(title).font(.system(size: 16, weight: .semibold)).textSelection(.enabled)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.callout.monospaced()).foregroundStyle(colors.secondary)
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(subtitle)
                }
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .buttonStyle(DashboardActionStyle(colors: colors))
        }
        .padding(16)
        .background(DashboardPlate(colors: colors))
    }
}
