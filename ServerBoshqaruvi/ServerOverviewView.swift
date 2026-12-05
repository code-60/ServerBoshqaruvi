import SwiftUI

struct ServerWorkspaceView: View {
    private enum Section: String, CaseIterable, Identifiable {
        case overview = "Обзор"
        case sites = "Сайты"
        case databases = "Базы данных"
        case files = "Файлы"
        case backups = "Бэкапы"
        case certificates = "SSL"

        var id: Self { self }

        var symbol: String {
            switch self {
            case .overview: "gauge.with.dots.needle.67percent"
            case .sites: "globe"
            case .databases: "cylinder"
            case .files: "folder"
            case .backups: "clock.arrow.circlepath"
            case .certificates: "lock"
            }
        }

        var isAvailable: Bool { self == .overview || self == .files }
    }

    let server: Server
    let returnToCatalog: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var section: Section = .overview
    @State private var sidebarVisible = true
    @State private var showLogin = false
    @State private var transferToCancel: String?
    @State private var session: SSHConnection?
    @State private var sessionWatcher: Task<Void, Never>?
    @State private var files: ServerFiles?
    @State private var overview: ServerOverview?
    @State private var refreshTask: Task<Void, Never>?
    @State private var overviewError: String?

    private var palette: DashboardColors { DashboardColors(scheme) }

    init(server: Server, connection: SSHConnection, returnToCatalog: @escaping () -> Void) {
        self.server = server
        self.returnToCatalog = returnToCatalog
        _session = State(initialValue: connection)
        _files = State(initialValue: ServerFiles(connection: connection))
    }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 900
            HStack(spacing: 0) {
                if sidebarVisible {
                    sidebar.frame(width: compact ? 180 : 208)
                    Divider()
                }
                VStack(spacing: 0) {
                    workspaceHeader
                    Divider()
                    if section == .files, let files {
                        ServerFilesView(files: files)
                            .padding(compact ? 16 : 24)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView {
                            overviewContent(width: geometry.size.width - (sidebarVisible ? (compact ? 180 : 208) : 0) - (compact ? 32 : 48))
                                .padding(compact ? 16 : 24)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(server.name)
        .onAppear {
            if let session, sessionWatcher == nil { observe(session) }
        }
        .sheet(isPresented: $showLogin) {
            SSHLoginView(server: server, didConnect: connected)
        }
        .confirmationDialog(
            "Прервать передачу и отключиться?",
            isPresented: Binding(get: { transferToCancel != nil }, set: { if !$0 { transferToCancel = nil } }),
            titleVisibility: .visible,
            presenting: transferToCancel
        ) { _ in
            Button("Прервать и отключиться", role: .destructive, action: leaveWorkspace)
            Button("Остаться", role: .cancel) {}
        } message: { Text($0) }
        .onDisappear(perform: disconnect)
    }

    private var workspaceHeader: some View {
        HStack(spacing: 10) {
            Button(sidebarVisible ? "Скрыть боковую панель" : "Показать боковую панель", systemImage: "sidebar.left") {
                sidebarVisible.toggle()
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(sidebarVisible ? "Скрыть боковую панель" : "Показать боковую панель")
            Button("Серверы", systemImage: "chevron.left", action: requestLeave)
                .buttonStyle(.borderless)
            Divider().frame(height: 18)
            Text(server.name).font(.headline).lineLimit(1).help(server.name)
            Spacer(minLength: 4)
            if session != nil {
                HStack(spacing: 5) {
                    Circle().fill(palette.success).frame(width: 6, height: 6).accessibilityHidden(true)
                    Text("Подключено")
                }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.success)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(palette.raised, in: RoundedRectangle(cornerRadius: 5))
                    .fixedSize()
                Button("Отключить", action: requestLeave)
                    .buttonStyle(DashboardActionStyle(colors: palette))
            } else {
                Button("Подключиться снова") { showLogin = true }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.panel)
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    RackMark(color: palette.marker).frame(width: 23, height: 23)
                    Text("ServerBoshqaruvi").font(.caption.weight(.semibold)).lineLimit(1)
                }
                .padding(.horizontal, 8).padding(.vertical, 9)
                Divider().padding(.bottom, 6)
                ForEach(Section.allCases) { item in
                    Button {
                        section = item
                    } label: {
                        HStack {
                            Label(item.rawValue, systemImage: item.symbol)
                            Spacer(minLength: 1)
                            if !item.isAvailable {
                                Text("Готовится").font(.caption2)
                            }
                        }
                        .foregroundStyle(section == item ? palette.marker : (item.isAvailable ? palette.text : palette.secondary))
                        .padding(.horizontal, 9)
                        .frame(height: 34)
                        .background(section == item ? palette.selection : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(alignment: .leading) {
                            if section == item {
                                Capsule().fill(palette.marker).frame(width: 3).padding(.vertical, 6)
                                    .allowsHitTesting(false)
                            }
                        }
                        .overlay {
                            if section == item && contrast == .increased {
                                RoundedRectangle(cornerRadius: 8).strokeBorder(palette.marker).allowsHitTesting(false)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(section == item ? .isSelected : [])
                    .disabled(!item.isAvailable || (session == nil && item == .files))
                    .help(item.isAvailable ? item.rawValue : "Раздел готовится")
                }
            }
            .padding(9)
        }
        .frame(maxHeight: .infinity)
        .background(palette.panel)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Разделы сервера")
    }

    private func overviewContent(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Обзор").font(.system(size: 32, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    if let overview {
                        Text(overview.os + " · " + uptime(overview.uptime))
                            .foregroundStyle(palette.secondary)
                    }
                }
                Spacer(minLength: 4)
                if session != nil {
                    Button("Обновить", systemImage: "arrow.clockwise", action: refresh)
                        .buttonStyle(DashboardActionStyle(colors: palette))
                        .disabled(refreshTask != nil)
                }
            }
            if session == nil {
                Label("Соединение прервано", systemImage: "wifi.slash")
                    .foregroundStyle(palette.error)
            }
            if refreshTask != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Получаю данные сервера").foregroundStyle(palette.secondary)
                }
            }
            if let overviewError {
                Label(overviewError, systemImage: "exclamationmark.circle")
                    .foregroundStyle(palette.error)
            }
            if let overview {
                metrics(overview, width: width)
                if width >= 740 {
                    HStack(alignment: .top, spacing: 12) {
                        processes(overview)
                        disks(overview)
                    }
                } else {
                    processes(overview)
                    disks(overview)
                }
                Text("Обновлено " + overview.fetchedAt.formatted(date: .omitted, time: .standard))
                    .font(.caption)
                    .foregroundStyle(palette.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func metrics(_ overview: ServerOverview, width: CGFloat) -> some View {
        let used = overview.memoryTotal - overview.memoryAvailable
        let disk = overview.disks.first { $0.mount == "/" }
        let layout = width >= 580 ? AnyLayout(HStackLayout(alignment: .center, spacing: 14))
                                 : AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
        return layout {
            loadReadout(overview.load)
            VStack(spacing: 11) {
                capacity("Память", symbol: "memorychip", used: used, total: overview.memoryTotal, color: palette.marker)
                Divider()
                capacity("Диск /", symbol: "internaldrive", used: disk?.used, total: disk?.total, color: palette.success)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.raised, in: RoundedRectangle(cornerRadius: 10))
        }
        .padding(12)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(palette.border).allowsHitTesting(false))
    }

    private func loadReadout(_ load: [Double]) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Label("Средняя нагрузка", systemImage: "cpu")
                .font(.headline)
                .foregroundStyle(palette.secondary)
            HStack(alignment: .top, spacing: 8) {
                ForEach(Array(zip([1, 5, 15], load)), id: \.0) { minute, value in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(value, format: .number.precision(.fractionLength(2)))
                            .font(.system(size: minute == 1 ? 37 : 26, weight: .semibold, design: .monospaced))
                            .foregroundStyle(minute == 1 ? palette.marker : palette.text)
                            .lineLimit(1).minimumScaleFactor(0.57)
                            .textSelection(.enabled)
                        Text("\(minute) мин")
                            .font(.caption).monospacedDigit()
                            .foregroundStyle(palette.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 59, alignment: .bottomLeading)
                    .accessibilityElement(children: .combine)
                }
            }
            Rectangle().fill(palette.border).frame(height: 1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func capacity(_ title: String, symbol: String, used: Int64?, total: Int64?, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Label(title, systemImage: symbol).font(.subheadline.weight(.semibold)).fixedSize()
                Spacer(minLength: 3)
                if let used, let total {
                    Text(Double(used) / Double(total), format: .percent.precision(.fractionLength(0)))
                        .font(.system(size: 19, weight: .semibold, design: .monospaced))
                        .foregroundStyle(color)
                        .fixedSize()
                } else {
                    Text("Нет данных").font(.caption).foregroundStyle(palette.secondary)
                }
            }
            if let used, let total {
                Text(bytes(used) + " / " + bytes(total))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(palette.secondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                SegmentedCapacity(fraction: Double(used) / Double(total), fill: color, track: palette.border)
                    .frame(height: 7)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func panel<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border).allowsHitTesting(false))
    }

    private func disks(_ overview: ServerOverview) -> some View {
        panel("Диски") {
            if overview.disks.isEmpty {
                Text("Локальные файловые системы не обнаружены.").foregroundStyle(palette.secondary)
            }
            ForEach(overview.disks) { disk in
                Divider()
                HStack {
                    Label(disk.mount, systemImage: "internaldrive").font(.body.monospaced()).textSelection(.enabled)
                    Spacer()
                    Text(bytes(disk.used) + " / " + bytes(disk.total)).monospacedDigit()
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func processes(_ overview: ServerOverview) -> some View {
        panel("Процессы") {
            ForEach(ServerOverview.Service.allCases) { service in
                let found = overview.services.contains(service)
                Divider()
                HStack {
                    Text(service.rawValue)
                    Spacer()
                    Label(found ? "Обнаружен" : "Не найден", systemImage: found ? "checkmark.circle" : "minus.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(found ? palette.success : palette.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .background(found ? palette.selection : palette.raised, in: RoundedRectangle(cornerRadius: 5))
                }
            }
        }
    }

    private func requestLeave() {
        if let name = files?.activeTransferName { transferToCancel = name } else { leaveWorkspace() }
    }

    private func leaveWorkspace() {
        disconnect()
        returnToCatalog()
    }

    private func connected(_ connection: SSHConnection) {
        overview = nil
        session = connection
        files = ServerFiles(connection: connection)
        observe(connection)
    }

    private func observe(_ connection: SSHConnection) {
        sessionWatcher = Task {
            await connection.waitForClose()
            guard !Task.isCancelled else { return }
            disconnect()
        }
        refresh()
    }

    private func refresh() {
        guard refreshTask == nil, let session else { return }
        overviewError = nil
        refreshTask = Task {
            defer { if !Task.isCancelled { refreshTask = nil } }
            do {
                let snapshot = try await session.loadOverview()
                try Task.checkCancellation()
                overview = snapshot
            } catch {
                guard !Task.isCancelled else { return }
                overviewError = "Не удалось обновить обзор. " + error.localizedDescription
            }
        }
    }

    private func disconnect() {
        refreshTask?.cancel()
        refreshTask = nil
        sessionWatcher?.cancel()
        sessionWatcher = nil
        files?.close()
        files = nil
        session?.close()
        session = nil
        section = .overview
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .binary)
    }

    private func uptime(_ seconds: Int64) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: TimeInterval(seconds)) ?? String(seconds) + " с"
    }
}

private struct SegmentedCapacity: View {
    let fraction: Double
    let fill: Color
    let track: Color

    var body: some View {
        Canvas { context, size in
            let segments = 22
            let gap = min(3, size.width / 90)
            let width = (size.width - gap * Double(segments - 1)) / Double(segments)
            guard width > 0 else { return }
            let active = min(1, max(0, fraction)) * Double(segments)
            for index in 0..<segments {
                let rect = CGRect(x: Double(index) * (width + gap), y: 0, width: width, height: size.height)
                let portion = min(1, max(0, active - Double(index)))
                context.fill(Path(roundedRect: rect, cornerRadius: 1.2), with: .color(track))
                if portion > 0 {
                    let filled = CGRect(x: rect.minX, y: 0, width: width * portion, height: size.height)
                    context.fill(Path(roundedRect: filled, cornerRadius: 1.2), with: .color(fill))
                }
            }
        }
    }
}

struct SSHLoginView: View {
    let server: Server
    let didConnect: (SSHConnection) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var passwordFocused: Bool
    @State private var password = ""
    @State private var newFingerprint: String?
    @State private var errorMessage: String?
    @State private var loginTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Подключение по SSH").font(.title2.weight(.semibold))
            Text(server.name).font(.headline)
            Text("root@\(server.endpoint)").font(.body.monospaced()).foregroundStyle(.secondary)
            SecureField("Пароль root", text: $password)
                .focused($passwordFocused)
                .disabled(loginTask != nil)

            if let newFingerprint {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Первое подключение", systemImage: "key")
                        .font(.headline)
                    Text(newFingerprint).font(.caption.monospaced()).textSelection(.enabled)
                    Text("Сверьте этот отпечаток через уже доверенный доступ к серверу.")
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if loginTask != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(newFingerprint == nil ? "Войти" : "Отпечаток совпадает. Войти", action: logIn)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(newFingerprint == nil ? .defaultAction : nil)
                    .disabled(password.isEmpty || loginTask != nil)
            }
        }
        .frame(width: 440)
        .padding(24)
        .onAppear { passwordFocused = true }
        .onDisappear {
            loginTask?.cancel()
            password = ""
        }
    }

    private func logIn() {
        guard loginTask == nil, !password.isEmpty else { return }
        let preference = "SSHHostFingerprints"
        let endpoint = server.endpoint.lowercased()
        var fingerprints = UserDefaults.standard.dictionary(forKey: preference) as? [String: String] ?? [:]
        if let newFingerprint {
            fingerprints[endpoint] = newFingerprint
            UserDefaults.standard.set(fingerprints, forKey: preference)
        }
        let trustedFingerprint = fingerprints[endpoint]
        let password = password
        newFingerprint = nil
        errorMessage = nil

        loginTask = Task {
            defer { loginTask = nil }
            do {
                let connection = try await SSHConnection.connect(
                    address: server.address, port: server.port, password: password, trustedFingerprint: trustedFingerprint
                )
                guard !Task.isCancelled else {
                    connection.close()
                    return
                }
                self.password = ""
                didConnect(connection)
                dismiss()
            } catch SSHFailure.unknownHost(let fingerprint) {
                if !Task.isCancelled { newFingerprint = fingerprint }
            } catch {
                guard !Task.isCancelled else { return }
                self.password = ""
                errorMessage = error.localizedDescription
                passwordFocused = true
            }
        }
    }
}
