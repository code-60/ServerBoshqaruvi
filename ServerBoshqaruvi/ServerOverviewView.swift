import SwiftUI

struct ServerWorkspaceView: View {
    private enum Section: String, CaseIterable, Identifiable {
        case overview = "Обзор"
        case sites = "Сайты"
        case databases = "Базы данных"
        case files = "Файлы"
        case backups = "Бэкапы"
        case certificates = "SSL"
        case services = "Службы"

        var id: Self { self }

        var symbol: String {
            switch self {
            case .overview: "gauge.with.dots.needle.67percent"
            case .sites: "globe"
            case .databases: "cylinder"
            case .files: "folder"
            case .backups: "clock.arrow.circlepath"
            case .certificates: "lock.shield"
            case .services: "gearshape.2"
            }
        }

        var page: HostingRequest.Action? {
            switch self {
            case .sites: .sites
            case .databases: .databases
            case .backups: .backups
            case .certificates: .certificates
            case .services: .services
            default: nil
            }
        }
    }

    let server: Server
    let returnToCatalog: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var section: Section = .overview
    @State private var sslTarget = ""
    @State private var sidebarVisible = true
    @State private var showLogin = false
    @State private var transferToCancel: String?
    @State private var session: SSHConnection?
    @State private var sessionWatcher: Task<Void, Never>?
    @State private var files: ServerFiles?
    @State private var overview: ServerOverview?
    @State private var refreshTask: Task<Void, Never>?
    @State private var overviewError: String?
    @State private var changing = false
    @State private var history: [ServerOverview] = []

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
                    } else if let page = section.page, let session, let files {
                        HostingView(page: page, server: server, connection: session, filesBusy: files.busy,
                                    sslTarget: sslTarget, changing: $changing) { path in
                            guard !files.busy else { return }
                            files.browse(path)
                            section = .files
                        } navigate: { action, domain in
                            if let target = Section.allCases.first(where: { $0.page == action }) {
                                sslTarget = domain
                                section = target
                            }
                        }
                        .id(page)
                        .padding(compact ? 16 : 24)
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
        .task(id: section) {
            guard section == .overview else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { break }
                if session != nil { refresh() }
            }
        }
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
        navigationItem {
            let title = sidebarVisible ? "Скрыть боковую панель" : "Показать боковую панель"
            Button { sidebarVisible.toggle() } label: { navigationIcon("sidebar.left") }
                .accessibilityLabel(title)
                .help(title)
                .padding(.leading, 6)
                .padding(.trailing, 3)
        }
        navigationItem {
            Button(action: requestLeave) { navigationIcon("chevron.left") }
                .accessibilityLabel("Вернуться к списку серверов")
                .help("Вернуться к списку серверов")
                .disabled(changing)
                .padding(.leading, 3)
                .padding(.trailing, 28)
        }
        if session != nil {
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .primaryAction) { connectionStatus }
                    .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .primaryAction) { connectionStatus }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Отключить", systemImage: "power", action: requestLeave)
                    .disabled(changing)
                    .help("Отключить SSH")
            }
        } else {
            ToolbarItem(placement: .primaryAction) {
                Button("Подключиться снова", systemImage: "bolt.horizontal.circle") { showLogin = true }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    @ToolbarContentBuilder
    private func navigationItem<Content: View>(@ViewBuilder content: () -> Content) -> some ToolbarContent {
        let item = ToolbarItem(placement: .navigation) {
            content().buttonStyle(.plain).fixedSize()
        }
        if #available(macOS 26.0, *) {
            item.sharedBackgroundVisibility(.hidden)
        } else {
            item
        }
    }

    @ViewBuilder
    private func navigationIcon(_ symbol: String) -> some View {
        let icon = Image(systemName: symbol)
            .font(.system(size: 15, weight: .medium))
            .frame(width: 36, height: 36)
            .contentShape(Circle())
        if #available(macOS 26.0, *) {
            icon.glassEffect(.regular.interactive(), in: Circle())
        } else {
            icon.background(.regularMaterial, in: Circle())
        }
    }

    private var connectionStatus: some View {
        HStack(spacing: 7) {
            Circle().frame(width: 7, height: 7).accessibilityHidden(true)
            Text("Подключено").font(.callout.weight(.medium))
        }
        .foregroundStyle(palette.success)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(palette.success.opacity(0.1), in: Capsule())
        .fixedSize()
        .help("Активный SSH-сеанс")
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                VStack(alignment: .leading, spacing: 6) {
                    RackMark(color: palette.marker).frame(width: 37, height: 37)
                    Text(server.name).font(.headline).lineLimit(2)
                    Text(server.endpoint).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(palette.secondary)
                }
                .foregroundStyle(palette.text)
                .padding(.horizontal, 8).padding(.vertical, 9)
                .help(server.name + "\n" + server.endpoint)
                Divider().padding(.bottom, 6)
                ForEach(Section.allCases) { item in
                    if item == .backups {
                        Divider().padding(.vertical, 7)
                    }
                    Button {
                        sslTarget = ""
                        section = item
                        if item == .overview { refresh() }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: item.symbol).frame(width: 18).accessibilityHidden(true)
                            Text(item.rawValue).fontWeight(section == item ? .semibold : .regular)
                            Spacer(minLength: 1)
                        }
                        .foregroundStyle(section == item ? palette.marker : palette.text)
                        .padding(.horizontal, 9)
                        .frame(height: 37)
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
                    .disabled(changing || (session == nil && item != .overview))
                    .help(item.rawValue)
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
                    Text("Обзор").font(.system(size: 29, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    if let overview {
                        let description = overview.os + " · " + uptime(overview.uptime)
                        Text(verbatim: description)
                            .foregroundStyle(palette.secondary)
                            .lineLimit(2).help(description)
                    }
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 7) {
                    if session != nil {
                        Button("Обновить", systemImage: "arrow.clockwise", action: refresh)
                            .buttonStyle(DashboardActionStyle(colors: palette))
                            .disabled(refreshTask != nil)
                    }
                    if let overview {
                        Text("Обновлено " + overview.fetchedAt.formatted(date: .omitted, time: .standard))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(palette.secondary)
                    }
                }
                .fixedSize()
            }
            if session == nil {
                Label("Соединение прервано", systemImage: "wifi.slash")
                    .foregroundStyle(palette.error)
            }
            if refreshTask != nil && overview == nil {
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
                LoadHistory(samples: history, colors: palette, automaticUpdates: session != nil)
                if width >= 740 {
                    HStack(alignment: .top, spacing: 12) {
                        processes(overview)
                        disks(overview)
                    }
                } else {
                    processes(overview)
                    disks(overview)
                }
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
                        .layoutPriority(1)
                }
                .frame(minHeight: 22)
                .accessibilityElement(children: .combine)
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
                    Label(found ? "Обнаружен" : "Не найден", systemImage: found ? "checkmark.circle" : "minus.circle")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(found ? palette.success : palette.secondary)
                }
                .frame(minHeight: 22)
                .accessibilityElement(children: .combine)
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
        history.removeAll()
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
                history = Array((history + [snapshot]).suffix(40))
            } catch {
                guard !Task.isCancelled else { return }
                overviewError = "Не удалось обновить обзор. " + error.localizedDescription
            }
        }
    }

    private func disconnect() {
        changing = false
        refreshTask?.cancel()
        refreshTask = nil
        sessionWatcher?.cancel()
        sessionWatcher = nil
        files?.close()
        files = nil
        session?.close()
        session = nil
        sslTarget = ""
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

private struct LoadHistory: View {
    let samples: [ServerOverview]
    let colors: DashboardColors
    let automaticUpdates: Bool
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateLines

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Динамика нагрузки").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                ForEach(0..<3, id: \.self) { index in
                    HStack(spacing: 5) {
                        Path { line in
                            line.move(to: CGPoint(x: 1, y: 2))
                            line.addLine(to: CGPoint(x: 19, y: 2))
                        }
                        .stroke(series[index], style: stroke(index))
                        .frame(width: 20, height: 4)
                        .accessibilityHidden(true)
                        Text(["1 мин", "5 мин", "15 мин"][index]).font(.caption)
                    }
                }
            }
            if let first = samples.first, let last = samples.last {
                let maxLoad = max(1, ceil(samples.flatMap(\.load).max() ?? 0))
                let interval = max(15, last.fetchedAt.timeIntervalSince(first.fetchedAt))
                HStack(spacing: 10) {
                    VStack(alignment: .trailing) {
                        Text(maxLoad, format: .number)
                        Spacer()
                        Text("0")
                    }.font(.caption.monospacedDigit()).foregroundStyle(colors.secondary)
                    Canvas { context, size in
                        let height = size.height - 8
                        for row in 0...4 {
                            let y = 4 + CGFloat(row) * height / 4
                            var rule = Path()
                            rule.move(to: CGPoint(x: 0, y: y))
                            rule.addLine(to: CGPoint(x: size.width, y: y))
                            context.stroke(rule, with: .color(colors.border.opacity(0.65)), lineWidth: 0.6)
                        }
                        for index in [2, 1, 0] {
                            var line = Path()
                            var end = CGPoint.zero
                            for (offset, sample) in samples.enumerated() {
                                let seconds = sample.fetchedAt.timeIntervalSince(first.fetchedAt)
                                end = CGPoint(x: 4 + seconds / interval * (size.width - 8),
                                              y: 4 + height * (1 - sample.load[index] / maxLoad))
                                if offset == 0 { line.move(to: end) } else { line.addLine(to: end) }
                            }
                            if index == 0 && samples.count > 1 {
                                var area = line
                                area.addLine(to: CGPoint(x: end.x, y: height + 4))
                                area.addLine(to: CGPoint(x: 4, y: height + 4))
                                area.closeSubpath()
                                context.fill(area, with: .linearGradient(
                                    Gradient(colors: [colors.marker.opacity(0.17), .clear]),
                                    startPoint: CGPoint(x: 0, y: area.boundingRect.minY),
                                    endPoint: CGPoint(x: 0, y: size.height)))
                            }
                            context.stroke(line, with: .color(series[index]), style: stroke(index))
                            context.fill(Path(ellipseIn: CGRect(x: end.x-3, y: end.y-3, width: 6, height: 6)),
                                         with: .color(series[index]))
                        }
                    }
                    .accessibilityLabel("История нагрузки за текущий сеанс. Замеров " + String(samples.count))
                    .accessibilityValue(zip([1, 5, 15], last.load).map { minute, value in
                        "\(minute) мин " + value.formatted(.number.precision(.fractionLength(2)))
                    }.joined(separator: ", "))
                }
                .frame(height: 92)
                HStack {
                    Text(first.fetchedAt.formatted(date: .omitted, time: .standard))
                    Spacer()
                    if samples.count == 1 {
                        Text("Первый замер")
                    } else {
                        if automaticUpdates {
                            Text("Интервал 15 с")
                            Spacer()
                        }
                        Text(last.fetchedAt.formatted(date: .omitted, time: .standard))
                    }
                }
                .font(.caption.monospacedDigit()).foregroundStyle(colors.secondary)
            }
        }
        .padding(16)
        .background(DashboardPlate(colors: colors))
    }

    private var series: [Color] { [colors.marker, colors.chartBlue, colors.chartGold] }

    private func stroke(_ index: Int) -> StrokeStyle {
        let dash: [CGFloat] = switch index {
        case 1 where differentiateLines: [6, 4]
        case 2 where differentiateLines: [1, 4]
        default: []
        }
        return StrokeStyle(lineWidth: index == 0 ? 2.2 : 1.6, lineCap: .round, lineJoin: .round, dash: dash)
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
