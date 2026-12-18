import SwiftUI

struct HostingView: View {
    let page: HostingRequest.Action
    let server: Server
    let connection: SSHConnection
    let filesBusy: Bool
    let sslTarget: String
    @Binding var changing: Bool
    let openFiles: (String) -> Void
    let navigate: (HostingRequest.Action, String) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var data: HostingResponse?
    @State private var form: HostingRequest?
    @State private var cmsLookup: UUID?
    @State private var stack: OperationsResponse?
    @State private var cmsForm: OperationsResponse.Action?
    @State private var loading = false
    @State private var error: String?
    @State private var result: String?
    @State private var folder: String?
    @State private var detail: Detail?
    @State private var downloading: Task<Void, Never>?
    @State private var downloadStatus = BackupDownloadStatus()
    @State private var databaseInfo: DatabaseInfo?
    @State private var query = ""
    @State private var connections = false
    @State private var migration: HostingResponse.Site?
    @State private var siteFilter = SiteMigrationFilter.all
    @State private var exclusions: Set<String> = []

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
                if cmsLookup != nil {
                    ProgressView("Проверяю CMS…").controlSize(.small)
                }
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
            if downloading != nil {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(downloadStatus.title).font(.callout.monospacedDigit()).lineLimit(1)
                        ProgressView(value: downloadStatus.fraction).tint(colors.marker)
                    }
                    Button("Отменить") { downloading?.cancel() }
                        .buttonStyle(DashboardActionStyle(colors: colors))
                }
            }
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
        .task {
            if page == .certificates && !sslTarget.isEmpty {
                query = sslTarget
            }
            await refresh()
            if page == .certificates && !sslTarget.isEmpty {
                connections = data?.sslSites.contains { $0.name == sslTarget } == true
            }
        }
        .task(id: cmsLookup) {
            // Keep the site list usable while checking all eligible domains in one SSH request.
            guard let lookup = cmsLookup else { return }
            defer { if cmsLookup == lookup { cmsLookup = nil } }
            do {
                let response = try await connection.operations("stack", values: ["view": "cms"])
                guard !Task.isCancelled, cmsLookup == lookup else { return }
                stack = response
            } catch {
                guard !Task.isCancelled, cmsLookup == lookup else { return }
                self.error = "Не удалось проверить доступность CMS. " + error.localizedDescription
            }
        }
        .onDisappear { downloading?.cancel() }
        .onChange(of: sslTarget) { _, target in
            guard page == .certificates else { return }
            query = target
            connections = data?.sslSites.contains { $0.name == target } == true
        }
        .sheet(item: $migration, onDismiss: reloadExclusions) { site in
            SiteMigrationView(server: server, selected: site, connection: connection)
        }
        .sheet(item: $form) { command in
            HostingForm(request: command, server: server, data: data, connection: connection,
                        changing: $changing) { response in
                result = response.message
                folder = response.folder
                Task { await refresh(keepingResult: true) }
            }
        }
        .sheet(item: $cmsForm) { action in
            OperationForm(server: server, connection: connection, module: "stack", action: action,
                          busy: $changing) { message, failure in
                cmsForm = nil
                result = message
                await refresh(keepingResult: true)
                if let failure {
                    error = [failure, error].compactMap { $0 }.joined(separator: "\n")
                }
            }
        }
        .sheet(item: $databaseInfo) { info in DatabaseInspector(info: info) }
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
        cmsLookup = nil
        stack = nil
        error = nil
        if !keepingResult {
            result = nil
            folder = nil
        }
        do {
            data = try await connection.manage(HostingRequest(action: page))
            if page == .sites {
                reloadExclusions()
                if data?.needsCMSLookup == true { cmsLookup = UUID() }
            }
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
                if command.action == .tables {
                    databaseInfo = DatabaseInfo(id: command.name, response: answer)
                } else if let text = answer.detail {
                    detail = Detail(id: command.title + " · " + command.name, text: text)
                }
                result = answer.message
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func reloadExclusions() {
        let external = data?.readOnly == true ? data?.sites ?? [] : []
        exclusions = Set(external.compactMap { site in
            !site.managed && UserDefaults.standard.bool(forKey: server.migrationExclusionKey(site)) ? site.name : nil
        })
        if exclusions.isEmpty { siteFilter = .all }
    }

    @ViewBuilder private func sites(_ response: HostingResponse) -> some View {
        let all = response.sites ?? []
        let items = all.filter {
            siteFilter.matches($0, exclusions: exclusions)
                && (matches($0.name) || matches($0.path) || $0.aliases.contains(where: matches))
        }
        if !exclusions.isEmpty {
            Picker("Очередь переноса", selection: $siteFilter) {
                ForEach(SiteMigrationFilter.allCases, id: \.self) { filter in
                    let count = all.filter { filter.matches($0, exclusions: exclusions) }.count
                    Text(filter.rawValue + " · " + String(count)).tag(filter)
                }
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 410)
        }
        filterBar(siteFilter == .all ? "Всего сайтов" : siteFilter.rawValue, count: items.count)
        if let skipped = response.skipped, skipped > 0 {
            notice("Пропущено конфигураций — \(skipped). Список может быть неполным.",
                   icon: "exclamationmark.triangle", color: colors.chartGold)
        }
        if items.isEmpty {
            empty(query.isEmpty ? (siteFilter == .queued ? "Очередь пуста" : "Сайты не найдены") : "Нет совпадений",
                  symbol: "globe")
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
                if response.readOnly == true {
                    migrationActions(site)
                } else if response.readOnly == false {
                    ActionRow {
                        if !site.path.isEmpty { fileButton(site.path) }
                        Button("SSL", systemImage: "lock") { navigate(.certificates, site.name) }
                        if site.managed {
                            Button("Настройки", systemImage: "slider.horizontal.3") {
                                form = site.editRequest
                            }.disabled(response.warning?.isEmpty == false)
                        }
                        if let installer = stack?.cmsInstallation(for: site) {
                            Button(installer.title, systemImage: "square.and.arrow.down") {
                                cmsForm = installer
                            }
                            .help("Установить CMS на " + site.name)
                            .accessibilityLabel("Установить CMS на " + site.name)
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

    @ViewBuilder private func migrationActions(_ site: HostingResponse.Site) -> some View {
        let excluded = exclusions.contains(site.name)
        if excluded {
            Label("Исключён из переноса на этом Mac", systemImage: "minus.circle")
                .font(.callout).foregroundStyle(colors.secondary)
        }
        ActionRow {
            if !site.path.isEmpty { fileButton(site.path) }
            Button("SSL", systemImage: "lock") { navigate(.certificates, site.name) }
            if !site.managed {
                Button("Подготовка переноса…", systemImage: "list.clipboard") { migration = site }
                    .accessibilityLabel("Подготовка переноса " + site.name)
            }
            if excluded {
                Button("Вернуть в очередь", systemImage: "arrow.uturn.backward") {
                    UserDefaults.standard.removeObject(forKey: server.migrationExclusionKey(site))
                    reloadExclusions()
                }
                .help("Вернуть сайт в очередь на этом Mac. Настройки сервера сохранятся без изменений.")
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
        filterBar("MySQL / MariaDB · локальный сокет", count: items.count)
        if items.isEmpty { empty(query.isEmpty ? "Базы не найдены" : "Нет совпадений", symbol: "cylinder") }
        ForEach(items) { db in
            card(db.name, symbol: "cylinder", subtitle: bytes(db.size) + "  ·  Таблиц и представлений " + String(db.count)) {
                if db.actionable == false {
                    Text("Только просмотр. Для операций имя базы должно содержать латинские буквы, цифры или знак подчёркивания.")
                        .font(.callout).foregroundStyle(colors.secondary)
                } else {
                    databaseActions(db)
                }
            }
        }
    }

    private func databaseActions(_ db: HostingResponse.Database) -> some View {
        ActionRow {
            Button("Таблицы и доступ", systemImage: "tablecells") { read(.init(action: .tables, name: db.name)) }
            Button("Пользователь", systemImage: "person.badge.plus") {
                form = HostingRequest(action: .grant, name: db.name)
            }
            Button("Бэкап", systemImage: "archivebox") {
                form = HostingRequest(action: .backup, name: db.name, kind: "database")
            }
        }
    }

    @ViewBuilder private func certificates(_ response: HostingResponse) -> some View {
        let all = response.certificates ?? []
        let items = all.filter {
            if !sslTarget.isEmpty && query == sslTarget {
                return $0.linkedSites.contains(sslTarget) || $0.covers(sslTarget)
            }
            return matches($0.name) || $0.domains.contains(where: matches) || $0.linkedSites.contains(where: matches)
        }
        let sites = response.sslSites
        if !sites.isEmpty {
            Picker("Раздел SSL", selection: $connections) {
                Text("Сертификаты · \(all.count)").tag(false)
                Text("Подключение · \(sites.count)").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            .frame(maxWidth: 410)
        }
        if let skipped = response.skipped, skipped > 0 {
            notice("Пропущено файлов — \(skipped). Список может быть неполным.",
                   icon: "exclamationmark.triangle", color: colors.chartGold)
        }
        if connections && !sites.isEmpty {
            let filtered = sites.filter {
                if !sslTarget.isEmpty && query == sslTarget { return $0.name == sslTarget }
                return $0.names.contains(where: matches) || matches($0.certificate)
            }
            filterBar("Сайты приложения", count: filtered.count)
            if response.certbot != true {
                notice("Для выпуска и продления нужен Certbot.", icon: "info.circle", color: colors.secondary)
            } else if let schedule = response.certbotSchedule {
                notice(schedule, icon: "clock", color: colors.secondary)
            }
            if filtered.isEmpty { empty("Нет совпадений", symbol: "globe") }
            ForEach(filtered) { site in
                sslControls(site, response: response)
            }
        } else {
            filterBar("Всего сертификатов", count: items.count)
            if response.readOnly != false && response.warning?.isEmpty != false {
                notice("Только просмотр", icon: "eye", color: colors.secondary)
            }
            if items.isEmpty {
                empty(query.isEmpty ? "Сертификаты не найдены" : "Нет совпадений", symbol: "lock.shield")
            }
            ForEach(items) { cert in
                let now = Date.now.timeIntervalSince1970
                let expired = cert.expires <= now
                let upcoming = cert.starts > now
                card(cert.name, symbol: expired ? "exclamationmark.shield" : "seal",
                     subtitle: cert.domains.isEmpty ? "Домены не указаны" : cert.domains.joined(separator: ", "),
                     tint: expired ? colors.error : (upcoming ? colors.chartGold : colors.marker)) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) { certificateDates(cert) }.fixedSize()
                        VStack(alignment: .leading, spacing: 6) { certificateDates(cert) }
                    }
                    .font(.callout).foregroundStyle(colors.secondary)
                    if !cert.linkedSites.isEmpty {
                        Label("В сайтах · " + cert.linkedSites.joined(separator: ", "), systemImage: "link")
                            .font(.callout).foregroundStyle(colors.secondary).textSelection(.enabled)
                    }
                }
            }
        }
    }

    @ViewBuilder private func sslControls(_ site: HostingResponse.Site, response: HostingResponse) -> some View {
        let certs = response.choices(for: site.name)
        let imported = site.certificate.hasPrefix("sb-manual-")
        let active = response.certificates?.first {
            ($0.name == site.certificate && $0.selectable == true) ||
                (imported && $0.linkedSites.contains(site.name))
        }
        let available = certs.filter { $0.name != site.certificate }
        let linked = !site.certificate.isEmpty
        let inactive = response.certificates?.first { !linked && $0.selectable == true && $0.name == site.name }
        let bound = imported ? "Свой сертификат · ручное продление" : site.certificate
        let label = linked ? bound : (site.tls ? "Привязка не определена" : "Сертификат не подключён")
        card(site.name, symbol: linked ? "lock" : "lock.open", subtitle: label) {
            if !site.aliases.isEmpty {
                Text("Псевдонимы · " + site.aliases.joined(separator: ", "))
                    .font(.callout).foregroundStyle(colors.secondary).textSelection(.enabled)
            }
            if let active {
                certificateDates(active)
                let missing = active.missingNames(for: site)
                if !missing.isEmpty {
                    notice("Сертификат не покрывает " + missing.joined(separator: ", "),
                           icon: "exclamationmark.triangle", color: colors.error)
                }
            } else if linked {
                notice("Не удалось подтвердить текущий сертификат.", icon: "exclamationmark.triangle", color: colors.chartGold)
            } else if let inactive {
                Text("Доступен отдельный выпуск · " + inactive.name)
                certificateDates(inactive)
            }
            if let warning = site.renewalWarning, !warning.isEmpty {
                notice(warning, icon: "clock.badge.exclamationmark", color: colors.chartGold)
            }
            if !linked && site.tls {
                notice("Проверьте привязку в конфигурации Nginx.", icon: "info.circle", color: colors.secondary)
            } else {
                if !linked && available.isEmpty && inactive == nil,
                   let warning = site.issueWarning, !warning.isEmpty {
                    notice(warning, icon: "info.circle", color: colors.secondary)
                }
                ActionRow {
                    if let first = available.first {
                        Button(linked ? "Заменить…" : "Подключить…", systemImage: "link") {
                            form = site.tlsRequest(.attach, selected: first)
                        }
                    }
                    if response.canIssue(for: site) {
                        Button("Выпустить Let’s Encrypt…", systemImage: "plus") {
                            form = site.tlsRequest(.issue)
                        }
                    }
                    if let renewable = response.renewalCertificate(for: site) {
                        Button("Продление…", systemImage: "arrow.clockwise") {
                            form = site.tlsRequest(.renew, selected: renewable)
                        }
                    }
                    if linked {
                        Button("Отключить HTTPS…") {
                            form = site.tlsRequest(.detach)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func certificateDates(_ cert: HostingResponse.Certificate) -> some View {
        let now = Date.now
        let end = Date(timeIntervalSince1970: cert.expires)
        Label(cert.period, systemImage: "calendar").textSelection(.enabled)
        if end <= now {
            Label("Истёк", systemImage: "exclamationmark.circle").foregroundStyle(colors.error)
        } else if cert.starts > now.timeIntervalSince1970 {
            Label("Срок ещё не начался", systemImage: "clock").foregroundStyle(colors.chartGold)
        } else {
            let days = Calendar.current.dateComponents([.day], from: now, to: end).day ?? 0
            Label(days == 0 ? "Менее суток" : "Осталось \(days) дн.", systemImage: "clock")
                .foregroundStyle(days < 30 ? colors.chartGold : colors.success)
        }
    }

    @ViewBuilder private func services(_ response: HostingResponse) -> some View {
        let items = (response.services ?? []).filter { matches($0.name) }
        filterBar("Службы веб-стека", count: items.count)
        if items.isEmpty { empty(query.isEmpty ? "Службы веб-стека не обнаружены" : "Нет совпадений", symbol: "gearshape.2") }
        ForEach(items) { service in
            let running = service.state == "active"
            let stateName = ["active": "Работает", "inactive": "Остановлена", "failed": "Ошибка запуска"][service.state]
            card(service.name, symbol: "gearshape.2", subtitle: "", tint: service.state == "failed" ? colors.error : (running ? colors.success : colors.secondary)) {
                state(stateName ?? service.state, on: running)
                ActionRow {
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
        let items = (response.backups ?? []).filter { matches($0.source) || matches($0.time) }
        filterBar("Сохранено на сервере", count: items.count)
        if let skipped = response.skipped, skipped > 0 {
            notice("Не удалось прочитать копии — \(skipped). Проверьте файлы описания.", icon: "exclamationmark.triangle", color: colors.chartGold)
        }
        if items.isEmpty {
            empty(query.isEmpty ? "Нет доступных копий" : "Нет совпадений", symbol: "archivebox")
        }
        ForEach(items) { backup in
            let site = backup.kind == "site"
            let engine = backup.kind == "postgres" ? "PostgreSQL" : "MySQL / MariaDB"
            card(backup.source, symbol: site ? "globe" : "cylinder",
                 subtitle: (site ? "Файлы сайта" : engine) + "  ·  " + backup.time + "  ·  " + bytes(backup.size)) {
                if site {
                    Label(backup.hasMetadata ? "Владельцы, права и время изменения сохранены"
                                             : "Старая копия без точного восстановления прав",
                          systemImage: backup.hasMetadata ? "person.badge.shield.checkmark" : "info.circle")
                        .font(.callout).foregroundStyle(colors.secondary)
                }
                ActionRow {
                    Button("Скачать на Mac…", systemImage: "arrow.down.circle") {
                        download(backup)
                    }
                    fileButton(backup.path)
                    Button("Проверить") { read(.init(action: .verify, name: backup.name)) }
                    Button("Восстановить…") {
                        form = .init(action: .restore, name: backup.name, kind: backup.kind)
                    }
                }
            }
        }
    }

    private func download(_ backup: HostingResponse.Backup) {
        guard !blocked, downloading == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Скачать копию на Mac"
        panel.message = "В папке \(backup.name) будут данные и описание. Файлы не зашифрованы. Выберите защищённое место."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Скачать"
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        error = nil
        result = nil
        folder = nil
        changing = true
        let status = BackupDownloadStatus()
        downloadStatus = status
        downloading = Task {
            let access = parent.startAccessingSecurityScopedResource()
            defer {
                if access { parent.stopAccessingSecurityScopedResource() }
                changing = false
                downloading = nil
            }
            do {
                let sftp = try await connection.openSFTP()
                defer { sftp.close() }
                let url = try await sftp.downloadBackup(backup, into: parent) { done, total in
                    await status.update(done: done, total: total)
                }
                result = "SHA-256 проверена. Копия сохранена в \(url.path)"
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func filterBar(_ label: String, count: Int) -> some View {
        HStack {
            Text((query.isEmpty ? label : "Найдено") + "  ·  " + String(count))
                .font(.callout.weight(.medium)).monospacedDigit()
            Spacer(minLength: 8)
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                TextField("Поиск", text: $query).textFieldStyle(.plain)
                    .foregroundStyle(colors.text)
                if !query.isEmpty {
                    Button("Очистить поиск", systemImage: "xmark.circle.fill") { query = "" }
                        .labelStyle(.iconOnly).buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10).frame(minWidth: 110, maxWidth: 215, minHeight: 30)
            .background(colors.panel, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(colors.border).allowsHitTesting(false))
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

    private func card<Content: View>(_ title: String, symbol: String, subtitle: String, tint: Color? = nil,
                                     @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 13) {
            Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                .foregroundStyle(tint ?? colors.marker)
                .frame(width: 36, height: 36)
                .background((tint ?? colors.marker).opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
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

// The same action order is used with a narrow sidebar and at full window width.
private struct ActionRow: Layout {
    private let gap: CGFloat = 8

    private func positions(_ subviews: Subviews, width: CGFloat) -> ([CGPoint], CGSize) {
        var points = [CGPoint]()
        var x: CGFloat = 0, y: CGFloat = 0, height: CGFloat = 0, used: CGFloat = 0
        for child in subviews {
            let size = child.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                y += height + gap
                x = 0
                height = 0
            }
            points.append(CGPoint(x: x, y: y))
            height = max(height, size.height)
            used = max(used, x + size.width)
            x += size.width + gap
        }
        return (points, CGSize(width: used, height: y + height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        positions(subviews, width: proposal.width ?? .infinity).1
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (point, child) in zip(positions(subviews, width: bounds.width).0, subviews) {
            child.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }
}

private struct DatabaseInfo: Identifiable {
    let id: String
    let response: HostingResponse
}

private struct DatabaseInspector: View {
    let info: DatabaseInfo
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var access = false
    @State private var search = ""

    private var colors: DashboardColors { DashboardColors(scheme) }
    private func matches(_ value: String) -> Bool {
        search.isEmpty || value.localizedCaseInsensitiveContains(search)
    }

    var body: some View {
        let tables = info.response.tables ?? []
        let accounts = info.response.accounts ?? []
        VStack(alignment: .leading, spacing: 14) {
            Label(info.id, systemImage: "cylinder").font(.title2.weight(.semibold))
                .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            Picker("Сведения о базе", selection: $access) {
                Text("Таблицы и представления · \(tables.count)").tag(false)
                Text("Прямой доступ · \(accounts.count)").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            .onChange(of: access) { _, _ in search = "" }
            TextField(access ? "Найти пользователя или право" : "Найти таблицу или представление", text: $search)
                .textFieldStyle(.roundedBorder)
            if access {
                let rows = accounts.filter { matches($0.name) || $0.privileges.contains(where: matches) }
                if rows.isEmpty {
                    empty("Нет отдельных назначений")
                } else {
                    List(rows) { account in
                        VStack(alignment: .leading, spacing: 6) {
                            Label(account.name, systemImage: "person").fontWeight(.medium)
                            Text(account.privileges.joined(separator: ", ")).font(.callout.monospaced())
                                .foregroundStyle(colors.secondary).fixedSize(horizontal: false, vertical: true)
                            if account.grantable {
                                Label("Может передавать отдельные права", systemImage: "person.2")
                                    .font(.caption).foregroundStyle(colors.chartGold)
                            }
                        }
                        .textSelection(.enabled).padding(.vertical, 6)
                    }.listStyle(.inset)
                }
                caption("Назначения на уровне базы. Глобальные права, роли и отдельные таблицы не учтены.",
                        limited: info.response.moreGrants == true)
            } else {
                let rows = tables.filter { matches($0.name) }
                if rows.isEmpty {
                    empty("База пуста")
                } else {
                    Table(rows) {
                        TableColumn("Имя") { item in
                            Text(item.name).lineLimit(1).help(item.name).textSelection(.enabled)
                        }
                        TableColumn("Тип") { item in
                            Text(item.view ? "Представление" : "Таблица").foregroundStyle(colors.secondary)
                        }.width(115)
                        TableColumn("Размер") { item in
                            Text(item.view ? "—" : ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                .monospacedDigit()
                        }.width(95)
                    }
                }
                caption("Размеры приблизительные, включая индексы.", limited: info.response.moreTables == true)
            }
            HStack {
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.cancelAction)
                    .buttonStyle(DashboardActionStyle(colors: colors))
            }
        }
        .padding(22).frame(minWidth: 510, idealWidth: 620, minHeight: 330, idealHeight: 460)
        .background(colors.background)
    }

    private func empty(_ title: String) -> some View {
        ContentUnavailableView(search.isEmpty ? title : "Нет совпадений",
                               systemImage: access ? "person.2" : "tablecells")
    }

    private func caption(_ text: String, limited: Bool) -> some View {
        Text((limited ? "Показана часть списка. " : "") + text)
            .font(.caption).foregroundStyle(limited ? colors.chartGold : colors.secondary)
    }
}

@MainActor @Observable private final class BackupDownloadStatus {
    var title = "Проверяю описание копии…"
    var fraction = 0.0

    func update(done: UInt64, total: UInt64) {
        let value = total == 0 ? 1 : Double(done) / Double(total)
        guard done == total || done == 0 || value - fraction >= 0.002 else { return }
        fraction = value
        title = done == total ? "Сверяю размер и SHA-256…" : "Скачивание на Mac · " + value.formatted(.percent)
    }
}
