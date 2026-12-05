import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct CatalogView: View {
    let catalog: ServerCatalog
    @State private var selection: Server.ID?
    @State private var search = ""
    @State private var editor: EditorSession?
    @State private var alert: CatalogAlert?
    @State private var isImporting = false
    @State private var isExporting = false
    @State private var exportDocument: CatalogDocument?

    private var visibleServers: [Server] {
        catalog.servers
            .filter(matchesSearch)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var selectedServer: Server? {
        visibleServers.first { $0.id == selection }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(visibleServers) { server in
                    serverRow(server)
                        .tag(server.id)
                        .contextMenu {
                            Button("Редактировать…", systemImage: "pencil") {
                                editor = EditorSession(server: server)
                            }
                            Button("Удалить…", systemImage: "trash", role: .destructive) {
                                alert = .delete(server)
                            }
                        }
                }
            }
            .listStyle(.sidebar)
            .searchable(text: $search, placement: .sidebar, prompt: "Имя или адрес")
            .frame(minWidth: 210)
            .navigationSplitViewColumnWidth(min: 210, ideal: 252, max: 340)
        } detail: {
            detail
                .toolbar { toolbar }
        }
        .navigationSplitViewStyle(.balanced)
        .onAppear(perform: selectVisibleServer)
        .onChange(of: visibleServers.map(\.id), selectVisibleServer)
        .sheet(item: $editor) { session in
            ServerEditor(server: session.server) { server in
                let server = try catalog.save(server)
                if !matchesSearch(server) { search = "" }
                selection = server.id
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

    @ViewBuilder
    private var detail: some View {
        if let error = catalog.loadError {
            ContentUnavailableView {
                Label("Не удалось открыть каталог", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error.localizedDescription)
            } actions: {
                Button("Повторить", action: catalog.reload)
            }
        } else if let server = selectedServer {
            serverDetail(server)
        } else if catalog.servers.isEmpty {
            ContentUnavailableView {
                Label("Каталог пуст", systemImage: "server.rack")
            } description: {
                Text("Добавьте сервер по имени хоста или IP-адресу.")
            } actions: {
                Button("Добавить сервер", action: addServer)
                    .buttonStyle(.borderedProminent)
            }
        } else if visibleServers.isEmpty {
            ContentUnavailableView.search(text: search)
        } else {
            ContentUnavailableView("Выберите сервер", systemImage: "server.rack")
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button("Добавить сервер", systemImage: "plus", action: addServer)
                .keyboardShortcut("n", modifiers: .command)
                .help("Добавить сервер (⌘N)")
                .disabled(catalog.loadError != nil)
            Menu("Каталог", systemImage: "ellipsis.circle") {
                Button("Импортировать JSON…", systemImage: "square.and.arrow.down") {
                    isImporting = true
                }
                Button("Экспортировать JSON…", systemImage: "square.and.arrow.up", action: exportCatalog)
            }
            .help("Импорт и экспорт каталога")
            .disabled(catalog.loadError != nil)
        }
    }

    private func serverRow(_ server: Server) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(server.name)
                    .lineLimit(1)
                Text(server.address)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } icon: {
            Image(systemName: "server.rack")
                .foregroundStyle(.teal)
        }
        .padding(.vertical, 4)
    }

    private func serverDetail(_ server: Server) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                HStack(alignment: .top, spacing: 16) {
                    Image(systemName: "server.rack")
                        .font(.system(size: 27, weight: .medium))
                        .foregroundStyle(.teal)
                        .frame(width: 58, height: 58)
                        .background(.teal.opacity(0.13), in: RoundedRectangle(cornerRadius: 15))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 6) {
                        Text(server.name)
                            .font(.largeTitle.weight(.semibold))
                            .textSelection(.enabled)
                        HStack(spacing: 7) {
                            Text(server.address)
                                .font(.body.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Button("Копировать адрес", systemImage: "document.on.document") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(server.address, forType: .string)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Копировать адрес")
                        }
                    }

                    Spacer(minLength: 8)

                    Button("Редактировать", systemImage: "pencil") {
                        editor = EditorSession(server: server)
                    }
                    .keyboardShortcut("e", modifiers: .command)
                }

                Divider()
                ServerOverviewView(server: server)
                    .id("\(server.id)/\(server.address)/\(server.port)")

                if !server.notes.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Заметки")
                            .font(.headline)
                        Text(server.notes)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(30)
            .frame(maxWidth: .infinity)
        }
    }

    private func addServer() {
        editor = EditorSession(server: nil)
    }

    private func matchesSearch(_ server: Server) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || server.name.localizedStandardContains(query) || server.address.localizedStandardContains(query)
    }

    private func selectVisibleServer() {
        if selectedServer == nil {
            selection = visibleServers.first?.id
        }
    }

    private func importCatalog(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let hasAccess = url.startAccessingSecurityScopedResource()
            defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
            let result = try catalog.importData(Data(contentsOf: url))
            alert = .message("Импорт завершён", "Добавлено \(result.added), пропущено \(result.skipped).")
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
