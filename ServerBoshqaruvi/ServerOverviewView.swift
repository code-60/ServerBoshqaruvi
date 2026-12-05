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
        .toolbar { workspaceToolbar }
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

    @ToolbarContentBuilder
    private var workspaceToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button(sidebarVisible ? "Скрыть боковую панель" : "Показать боковую панель", systemImage: "sidebar.left") {
                sidebarVisible.toggle()
            }
            .help(sidebarVisible ? "Скрыть боковую панель" : "Показать боковую панель")
            Button("Серверы", systemImage: "chevron.left", action: requestLeave)
                .help("Вернуться к списку серверов")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if session != nil {
                HStack(spacing: 5) {
                    Circle().fill(palette.success).frame(width: 6, height: 6).accessibilityHidden(true)
                    Text("Подключено").font(.caption).foregroundStyle(palette.success)
                }
                .fixedSize()
                .help("Активный SSH-сеанс")
                Button("Отключить", systemImage: "power", action: requestLeave)
                    .help("Отключить SSH")
            } else {
                Button("Подключиться снова", systemImage: "bolt.horizontal.circle") { showLogin = true }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Image(systemName: "server.rack").accessibilityHidden(true)
                    Text(server.endpoint).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                }
                .foregroundStyle(palette.secondary)
                .padding(.horizontal, 8).padding(.vertical, 9)
                .help(server.endpoint)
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
                        .foregroundStyle(item.isAvailable ? palette.text : palette.secondary)
                        .padding(.horizontal, 9)
                        .frame(height: 34)
                        .background(section == item ? palette.selection : .clear, in: RoundedRectangle(cornerRadius: 8))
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
        let root = overview.disks.first { $0.mount == "/" }
        let load = loadReadout(overview.load)
        let memory = capacity("Память", symbol: "memorychip",
                              used: overview.memoryTotal - overview.memoryAvailable,
                              total: overview.memoryTotal, color: palette.marker)
        let disk = capacity("Диск /", symbol: "internaldrive", used: root?.used,
                            total: root?.total, color: palette.success)
        return Group {
            if width >= 710 {
                HStack(alignment: .top, spacing: 12) {
                    load
                    memory
                    disk
                }
            } else {
                VStack(spacing: 12) {
                    load
                    if width >= 420 {
                        HStack(alignment: .top, spacing: 12) {
                            memory
                            disk
                        }
                    } else {
                        memory
                        disk
                    }
                }
            }
        }
    }

    private func loadReadout(_ load: [Double]) -> some View {
        panel("Средняя нагрузка", symbol: "waveform.path") {
            Divider()
            HStack(alignment: .center, spacing: 9) {
                ForEach(Array(zip([1, 5, 15], load)), id: \.0) { minute, value in
                    if minute != 1 {
                        Rectangle().fill(palette.border).frame(width: 1, height: 47)
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(minute) мин")
                            .font(.caption).monospacedDigit()
                            .foregroundStyle(palette.secondary)
                        Text(value, format: .number.precision(.fractionLength(2)))
                            .font(.system(size: minute == 1 ? 34 : 24, weight: .semibold, design: .monospaced))
                            .foregroundStyle(minute == 1 ? palette.marker : palette.text)
                            .lineLimit(1).minimumScaleFactor(0.57)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(height: 90, alignment: .center)
        }
    }

    private func capacity(_ title: String, symbol: String, used: Int64?, total: Int64?, color: Color) -> some View {
        panel(title, symbol: symbol) {
            Divider()
            HStack(spacing: 6) {
                if let used, let total {
                    let ratio = Double(used) / Double(total)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(bytes(used)).font(.system(size: 17, weight: .semibold, design: .monospaced))
                            .lineLimit(1).minimumScaleFactor(0.74)
                        Text("из " + bytes(total)).font(.caption.monospacedDigit())
                            .foregroundStyle(palette.secondary)
                            .lineLimit(1).minimumScaleFactor(0.76)
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 0)
                    ZStack {
                        CapacityDial(fraction: ratio, color: color, track: palette.border,
                                     face: palette.panel)
                            .accessibilityHidden(true)
                        Text(ratio, format: .percent.precision(.fractionLength(0)))
                            .font(.system(size: 17, weight: .semibold, design: .monospaced))
                            .foregroundStyle(color)
                            .offset(y: 2)
                    }
                    .frame(width: 91, height: 87)
                } else {
                    Text("Нет данных").font(.callout).foregroundStyle(palette.secondary)
                    Spacer()
                }
            }
            .frame(height: 90)
            .accessibilityElement(children: .combine)
        }
    }

    private func panel<Content: View>(_ title: String, symbol: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.marker)
                        .frame(width: 23, height: 23)
                        .background(palette.panel, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(palette.border))
                        .accessibilityHidden(true)
                }
                Text(title).font(.system(size: symbol == nil ? 17 : 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DashboardPlate(colors: palette))
    }

    private func disks(_ overview: ServerOverview) -> some View {
        panel("Диски") {
            if overview.disks.isEmpty {
                Text("Локальные файловые системы не обнаружены.").foregroundStyle(palette.secondary)
            } else {
                columns("Точка монтирования", "Занято / всего")
            }
            ForEach(overview.disks) { disk in
                Divider()
                HStack {
                    Label(disk.mount, systemImage: "internaldrive").font(.body.monospaced()).textSelection(.enabled)
                        .lineLimit(1).truncationMode(.middle).help(disk.mount)
                    Spacer()
                    Text(bytes(disk.used) + " / " + bytes(disk.total)).monospacedDigit()
                        .font(.callout)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func processes(_ overview: ServerOverview) -> some View {
        panel("Процессы") {
            columns("Процесс", "Состояние")
            ForEach(ServerOverview.Service.allCases) { service in
                let found = overview.services.contains(service)
                Divider()
                HStack {
                    Text(service.rawValue)
                    Spacer()
                    HStack(spacing: 5) {
                        Circle().fill(found ? palette.success : palette.secondary.opacity(0.64))
                            .frame(width: 5, height: 5)
                            .accessibilityHidden(true)
                        Text(found ? "Обнаружен" : "Не найден")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(found ? palette.success : palette.secondary)
                }
            }
        }
    }

    private func columns(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name)
            Spacer()
            Text(value)
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(palette.secondary)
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

private struct CapacityDial: View {
    let fraction: Double
    let color: Color
    let track: Color
    let face: Color

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 - 9
            guard radius > 0 else { return }
            let active = min(1, max(0, fraction))
            let disc = CGRect(x: center.x - radius + 6, y: center.y - radius + 6,
                              width: 2 * radius - 12, height: 2 * radius - 12)
            context.fill(Path(ellipseIn: disc), with: .color(face.opacity(0.64)))
            for index in 0...20 {
                let angle = (135 + Double(index) * 13.5) * .pi / 180
                let major = index.isMultiple(of: 5)
                var tick = Path()
                let length: CGFloat = major ? 7 : 5.5
                tick.move(to: CGPoint(x: center.x + (radius + 4) * cos(angle),
                                      y: center.y + (radius + 4) * sin(angle)))
                tick.addLine(to: CGPoint(x: center.x + (radius + length) * cos(angle),
                                         y: center.y + (radius + length) * sin(angle)))
                context.stroke(tick, with: .color(major ? color.opacity(0.6) : track), lineWidth: major ? 1 : 0.7)
            }
            let style = StrokeStyle(lineWidth: 5, lineCap: .round)
            let full = Path { $0.addArc(center: center, radius: radius, startAngle: .degrees(135),
                                            endAngle: .degrees(405), clockwise: false) }
            context.stroke(full, with: .color(track), style: style)
            if active > 0 {
                let filled = Path { $0.addArc(center: center, radius: radius, startAngle: .degrees(135),
                                                  endAngle: .degrees(135 + 270 * active), clockwise: false) }
                context.stroke(filled, with: .linearGradient(Gradient(colors: [color.opacity(0.56), color]),
                    startPoint: CGPoint(x: 0, y: size.height),
                    endPoint: CGPoint(x: size.width, y: 0)), style: style)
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
