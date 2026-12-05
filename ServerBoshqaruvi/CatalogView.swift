import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct CatalogView: View {
    private struct Workspace {
        let server: Server
        let connection: SSHConnection
    }

    let catalog: ServerCatalog
    @AppStorage("HasShownWelcome") private var hasShownWelcome = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var showWelcome = false
    @State private var welcomeStarted = false
    @State private var skippedOnboarding = false
    @State private var selection: Server.ID?
    @State private var search = ""
    @State private var editor: EditorSession?
    @State private var login: Server?
    @State private var workspace: Workspace?
    @State private var alert: CatalogAlert?
    @State private var isImporting = false
    @State private var isExporting = false
    @State private var exportDocument: CatalogDocument?
    @AccessibilityFocusState private var screenHeadingFocused: Bool

    private var palette: DashboardColors { DashboardColors(scheme) }

    private var visibleServers: [Server] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalog.servers
            .filter { query.isEmpty || $0.name.localizedStandardContains(query) || $0.address.localizedStandardContains(query) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var selectedServer: Server? { visibleServers.first { $0.id == selection } }
    private var isStarting: Bool { !hasShownWelcome && !reduceMotion }
    private var onboarding: Bool { catalog.servers.isEmpty && !skippedOnboarding }

    var body: some View {
        Group {
            if let workspace {
                ServerWorkspaceView(server: workspace.server, connection: workspace.connection) {
                    self.workspace = nil
                }
                .id(workspace.server.id)
            } else if isStarting {
                welcome
                    .transition(.opacity)
            } else if catalog.loadError != nil {
                ContentUnavailableView {
                    Label("Не удалось открыть каталог", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(catalog.loadError?.localizedDescription ?? "")
                } actions: {
                    Button("Повторить", action: catalog.reload)
                }
            } else if onboarding {
                firstServer
                    .transition(.opacity)
            } else {
                home
                    .transition(.opacity)
                    .searchable(text: $search, placement: .toolbar, prompt: "Имя или адрес")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background)
        .foregroundStyle(palette.text)
        .tint(palette.accent)
        .toolbar { catalogToolbar }
        .onChange(of: reduceMotion, initial: true) { _, enabled in
            if enabled { hasShownWelcome = true }
        }
        .onChange(of: visibleServers.map(\.id), initial: true) { _, ids in
            if selectedServer == nil { selection = ids.first }
        }
        .sheet(item: $editor) { session in
            ServerEditor(server: session.server) { draft in
                let server = try catalog.save(draft)
                if !visibleServers.contains(where: { $0.id == server.id }) { search = "" }
                selection = server.id
            }
        }
        .sheet(item: $login) { server in
            SSHLoginView(server: server) { connection in
                workspace = Workspace(server: server, connection: connection)
            }
        }
        .alert(item: $alert, content: makeAlert)
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.json], onCompletion: importCatalog)
        .fileExporter(isPresented: $isExporting, document: exportDocument, contentType: .json, defaultFilename: "servers.json") { result in
            exportDocument = nil
            if case .failure(let error) = result {
                alert = .message("Не удалось экспортировать каталог", error.localizedDescription)
            }
        }
    }

    private var welcome: some View {
        VStack(spacing: 20) {
            ZStack {
                Circle().strokeBorder(palette.marker.opacity(0.25)).frame(width: 168)
                Circle().strokeBorder(palette.marker.opacity(0.13)).frame(width: 216)
                Image(systemName: "server.rack")
                    .font(.system(size: 66, weight: .light))
                    .foregroundStyle(palette.marker)
            }
            .frame(height: 216)
            .scaleEffect(showWelcome ? 1 : 0.96)
            .opacity(showWelcome ? 1 : 0)
            .accessibilityHidden(true)
            VStack(spacing: 8) {
                Text("ServerBoshqaruvi").font(.system(size: 36, weight: .semibold))
                Text("Панель управления серверами").foregroundStyle(palette.secondary)
            }
            .opacity(showWelcome ? 1 : 0)
            .animation(.easeOut(duration: 0.22).delay(0.08), value: showWelcome)
        }
        .task {
            guard !welcomeStarted else { return }
            welcomeStarted = true
            withAnimation(.easeOut(duration: 0.3)) { showWelcome = true }
            do {
                try await Task.sleep(for: .milliseconds(460))
                withAnimation(.easeInOut(duration: 0.2)) { hasShownWelcome = true }
            } catch {
                welcomeStarted = false
            }
        }
    }

    private var firstServer: some View {
        ZStack {
            WorldMapView(servers: [], selection: nil) { _ in }
                .opacity(0.27)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            VStack(spacing: 14) {
                Image(systemName: "server.rack")
                    .font(.system(size: 29))
                    .foregroundStyle(palette.marker)
                    .frame(width: 58, height: 58)
                    .background(palette.raised, in: RoundedRectangle(cornerRadius: 13))
                    .accessibilityHidden(true)
                Text("Добавьте первый сервер")
                    .font(.system(size: 28, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($screenHeadingFocused)
                Text("Укажите адрес сервера и подключитесь по SSH.")
                    .foregroundStyle(palette.secondary)
                    .multilineTextAlignment(.center)
                Button("Добавить сервер", action: addServer)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                Button("Позже") { skippedOnboarding = true }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.secondary)
            }
            .padding(32)
            .frame(maxWidth: 480)
            .background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border).allowsHitTesting(false))
            .padding()
        }
        .padding(12)
        .onAppear { screenHeadingFocused = true }
    }

    private var home: some View {
        GeometryReader { proxy in
            let compact = proxy.size.width < 900
            let listWidth = compact ? 248 : min(380, max(320, proxy.size.width * 0.3))
            HStack(spacing: 12) {
                WorldMapView(servers: visibleServers, selection: selection) { selection = $0 }
                    .layoutPriority(1)
                serverList
                    .frame(width: listWidth)
            }
            .padding(compact ? 12 : 16)
        }
        .navigationTitle("Серверы")
    }

    private var serverList: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Мои серверы")
                .font(.system(size: 17, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($screenHeadingFocused)
            if catalog.servers.isEmpty {
                ContentUnavailableView {
                    Label("Каталог пуст", systemImage: "server.rack")
                } description: {
                    Text("Добавьте сервер по имени хоста или IP-адресу.")
                } actions: {
                    Button("Добавить сервер", action: addServer).buttonStyle(.borderedProminent)
                }
            } else if visibleServers.isEmpty {
                ContentUnavailableView {
                    Label("Серверы не найдены", systemImage: "magnifyingglass")
                } actions: {
                    Button("Очистить поиск") { search = "" }
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(visibleServers) { server in
                                serverCard(server).id(server.id)
                            }
                        }
                        .padding(2)
                    }
                    .onChange(of: selection) { _, id in
                        guard let id else { return }
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                            proxy.scrollTo(id)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border).allowsHitTesting(false))
        .onAppear { screenHeadingFocused = true }
    }

    private func serverCard(_ server: Server) -> some View {
        let isSelected = selection == server.id
        let address = server.port == 22 ? server.address : server.endpoint
        return HStack(spacing: 8) {
            Button {
                selection = server.id
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "server.rack")
                        .foregroundStyle(palette.marker)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(server.name)
                            .font(.headline)
                            .lineLimit(1)
                        Text(server.location?.label ?? "Место не указано")
                            .font(.caption)
                            .lineLimit(2)
                        Text(address)
                            .font(.caption.monospaced())
                            .lineLimit(1).truncationMode(.middle)
                        if isSelected, !server.notes.isEmpty {
                            Text(server.notes)
                                .font(.caption)
                                .lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .foregroundStyle(palette.text)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .help([server.name, address, server.notes].filter { !$0.isEmpty }.joined(separator: "\n"))

            Button("Войти") {
                selection = server.id
                login = server
            }
            .buttonStyle(.borderedProminent)
            .fixedSize()
            .accessibilityLabel("Войти, " + server.name)
        }
        .padding(10)
        .background(isSelected ? palette.selection : palette.raised, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(isSelected || contrast == .increased ? palette.marker : palette.border)
                .allowsHitTesting(false)
        }
        .contextMenu { serverActions(server) }
    }

    @ViewBuilder
    private func serverActions(_ server: Server) -> some View {
        Button("Редактировать…", systemImage: "pencil") { editor = EditorSession(server: server) }
        Button("Копировать адрес", systemImage: "document.on.document") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(server.address, forType: .string)
        }
        Button("Удалить…", systemImage: "trash", role: .destructive) { alert = .delete(server) }
    }

    @ToolbarContentBuilder
    private var catalogToolbar: some ToolbarContent {
        if workspace == nil && !isStarting && catalog.loadError == nil {
            ToolbarItemGroup(placement: .primaryAction) {
                if !onboarding {
                    Button("Добавить сервер", systemImage: "plus", action: addServer)
                        .keyboardShortcut("n", modifiers: .command)
                        .help("Добавить сервер (⌘N)")
                }
                Menu("Каталог", systemImage: "ellipsis.circle") {
                    Button("Импортировать JSON…", systemImage: "square.and.arrow.down") { isImporting = true }
                    Button("Экспортировать JSON…", systemImage: "square.and.arrow.up", action: exportCatalog)
                    if let selectedServer {
                        Divider()
                        Button("Редактировать…", systemImage: "pencil") { editor = EditorSession(server: selectedServer) }
                            .keyboardShortcut("e", modifiers: .command)
                    }
                }
                .help("Импорт и экспорт каталога")
            }
        }
    }

    private func addServer() { editor = EditorSession(server: nil) }

    private func importCatalog(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let hasAccess = url.startAccessingSecurityScopedResource()
            defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
            let result = try catalog.importData(Data(contentsOf: url))
            if result.added > 0 { search = "" }
            alert = .message("Импорт завершён", "Добавлено " + String(result.added) + ", пропущено " + String(result.skipped) + ".")
        } catch {
            alert = .message("Не удалось импортировать каталог", error.localizedDescription)
        }
    }

    private func exportCatalog() {
        do {
            exportDocument = CatalogDocument(data: try catalog.exportData())
            isExporting = true
        } catch {
            alert = .message("Не удалось экспортировать каталог", error.localizedDescription)
        }
    }

    private func makeAlert(_ alert: CatalogAlert) -> Alert {
        switch alert {
        case .message(let title, let message):
            Alert(title: Text(title), message: Text(message))
        case .delete(let server):
            Alert(
                title: Text("Удалить сервер из каталога?"),
                message: Text(server.name),
                primaryButton: .destructive(Text("Удалить")) {
                    do {
                        try catalog.remove(server.id)
                    } catch {
                        self.alert = .message("Не удалось удалить сервер", error.localizedDescription)
                    }
                },
                secondaryButton: .cancel(Text("Отмена"))
            )
        }
    }
}

private struct EditorSession: Identifiable {
    let id = UUID()
    let server: Server?
}

private enum CatalogAlert: Identifiable {
    case message(String, String)
    case delete(Server)

    var id: String {
        switch self {
        case .message(let title, let message): return title + message
        case .delete(let server): return server.id.uuidString
        }
    }
}

private struct CatalogDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data = contents
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
