import AppKit
import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class ServerFiles {
    struct Operation: Identifiable {
        enum Kind {
            case createFile, createFolder, edit(RemoteText), remove(RemoteFile)
        }

        let id = UUID()
        let folder: String
        let kind: Kind
    }

    struct Transfer: Identifiable {
        enum Direction { case upload, download }

        let id = UUID()
        let direction: Direction
        let name: String
        let local: URL
        let remote: String
        let scope: URL
    }

    private let connection: SSHConnection
    private var client: SFTPClient?
    private var task: Task<Void, Never>?
    private(set) var path: String?
    private(set) var entries: [RemoteFile] = []
    private(set) var progress: (done: UInt64, total: UInt64)?
    private(set) var activeTransfer: Transfer?
    var activeTransferName: String? { activeTransfer?.name }
    private(set) var message: String?
    private(set) var errorMessage: String?
    var selection: Data?
    var replacement: Transfer?
    var operation: Operation?

    var busy: Bool { task != nil }
    var selected: RemoteFile? { entries.first { $0.id == selection } }

    init(connection: SSHConnection) {
        self.connection = connection
    }

    func browse(_ target: String) {
        replacement = nil
        run { sftp in
            try await self.load(target, using: sftp)
        }
    }

    func open(_ file: RemoteFile) {
        guard let path, !busy else { return }
        selection = file.id
        switch file.kind {
        case .directory:
            browse(SFTPClient.join(path, file.name))
        case .file:
            run { sftp in
                let document = try await sftp.openText(file, in: path)
                try Task.checkCancellation()
                self.present(.edit(document))
            }
        case .other: break
        }
    }

    func present(_ kind: Operation.Kind) {
        guard let path, operation == nil, replacement == nil else { return }
        message = nil
        errorMessage = nil
        operation = Operation(folder: path, kind: kind)
    }

    func apply(_ operation: Operation, name: String, text: String) {
        guard operation.id == self.operation?.id, operation.folder == path else { return }
        let folder = operation.folder
        run { sftp in
            switch operation.kind {
            case .createFile:
                try await sftp.writeText(text, in: folder, name: name)
                self.message = "Создан файл \(name)"
                self.selection = Data(name.utf8)
            case .createFolder:
                try await sftp.createFolder(in: folder, name: name)
                self.message = "Создана папка \(name)"
                self.selection = Data(name.utf8)
            case .edit(let document):
                try await sftp.writeText(text, in: folder, name: document.file.name, replacing: document)
                self.message = "Сохранён файл \(document.file.name)"
            case .remove(let file):
                try await sftp.remove(file, in: folder)
                self.message = file.kind == .directory ? "Удалена папка \(file.name)" : "Удалён файл \(file.name)"
                self.selection = nil
            }
            self.operation = nil
            try await self.load(folder, using: sftp)
        }
    }

    func chooseUpload(_ url: URL) {
        guard let path, SFTPClient.validName(url.lastPathComponent) else { return }
        let transfer = Transfer(direction: .upload, name: url.lastPathComponent, local: url,
                                remote: SFTPClient.join(path, url.lastPathComponent), scope: url)
        run { sftp in
            if try await sftp.fileExists(transfer.remote) {
                self.replacement = transfer
            } else {
                try await self.send(transfer, replacing: false, using: sftp)
            }
        }
    }

    func chooseDownload(_ folder: URL, file: RemoteFile) {
        guard let path, file.kind == .file else { return }
        let transfer = Transfer(direction: .download, name: file.name,
                                local: folder.appending(path: file.name), remote: SFTPClient.join(path, file.name), scope: folder)
        run { sftp in
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            if FileManager.default.fileExists(atPath: transfer.local.path) {
                self.replacement = transfer
            } else {
                try await self.send(transfer, replacing: false, using: sftp)
            }
        }
    }

    func replace(_ transfer: Transfer) {
        guard replacement?.id == transfer.id, !busy else { return }
        replacement = nil
        run { sftp in try await self.send(transfer, replacing: true, using: sftp) }
    }

    func close() {
        replacement = nil
        operation = nil
        task?.cancel()
        client?.close()
        client = nil
    }

    private func run(_ action: @escaping (SFTPClient) async throws -> Void) {
        guard task == nil else { return }
        errorMessage = nil
        message = nil
        task = Task {
            defer {
                task = nil
                progress = nil
            }
            do {
                let sftp: SFTPClient
                if let client, client.isActive {
                    sftp = client
                } else {
                    sftp = try await connection.openSFTP()
                    if Task.isCancelled {
                        sftp.close()
                        return
                    }
                    client = sftp
                }
                try await action(sftp)
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    private func load(_ target: String, using sftp: SFTPClient) async throws {
        let folder = try await sftp.directory(target)
        try Task.checkCancellation()
        if path != folder.path || !folder.files.contains(where: { $0.id == selection }) { selection = nil }
        path = folder.path
        entries = folder.files
    }

    private func send(_ transfer: Transfer, replacing: Bool, using sftp: SFTPClient) async throws {
        activeTransfer = transfer
        defer { activeTransfer = nil }
        let scope = transfer.scope
        let access = scope.startAccessingSecurityScopedResource()
        defer { if access { scope.stopAccessingSecurityScopedResource() } }
        let update: @Sendable (UInt64, UInt64) async -> Void = { [weak self] done, total in
            await self?.updateProgress(done: done, total: total)
        }

        switch transfer.direction {
        case .upload:
            try await sftp.upload(transfer.local, to: transfer.remote, replacing: replacing, progress: update)
            message = "Загружен файл \(transfer.name)"
            if let path { try await load(path, using: sftp) }
        case .download:
            try await sftp.download(transfer.remote, to: transfer.local, replacing: replacing, progress: update)
            message = "Скачан файл \(transfer.name)"
        }
    }

    private func updateProgress(done: UInt64, total: UInt64) {
        progress = (done, total)
    }
}

struct ServerFilesView: View {
    @Bindable var files: ServerFiles
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var colors: DashboardColors { DashboardColors(scheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    heading
                    Spacer(minLength: 0)
                    actions
                }
                VStack(alignment: .leading, spacing: 10) {
                    heading
                    actions
                }
            }
            if let path = files.path {
                VStack(spacing: 0) {
                    locationBar(path)
                    Divider()
                    if let transfer = files.replacement {
                        confirmReplacement(transfer)
                        Divider()
                    }
                    fileTable
                    Divider()
                    statusBar
                }
                .background(colors.panel)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(contrast == .increased ? colors.secondary : colors.border)
                        .allowsHitTesting(false)
                }
            } else if let error = files.errorMessage, !files.busy {
                ContentUnavailableView {
                    Label("Не удалось открыть папку", systemImage: "folder.badge.questionmark")
                } description: {
                    Text(error).textSelection(.enabled)
                } actions: {
                    Button("Повторить загрузку папки") { files.browse(".") }
                        .buttonStyle(DashboardActionStyle(colors: colors))
                }
            } else {
                ProgressView("Открываю папку по SFTP…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(item: $files.operation) { operation in
            RemoteFileForm(files: files, operation: operation)
        }
        .onAppear { if files.path == nil { files.browse(".") } }
        .onDisappear { files.replacement = nil }
    }

    private var blocked: Bool { files.busy || files.replacement != nil || files.operation != nil }

    private func confirmReplacement(_ transfer: ServerFiles.Transfer) -> some View {
        let upload = transfer.direction == .upload
        let path = upload ? transfer.remote : transfer.local.path
        return VStack(alignment: .leading, spacing: 7) {
            Label(upload ? "Заменить файл на сервере?" : "Заменить файл на Mac?",
                  systemImage: "exclamationmark.triangle")
                .font(.headline)
            Text(verbatim: path)
                .font(.callout.monospaced()).lineLimit(2).truncationMode(.middle)
                .textSelection(.enabled).help(path)
            HStack {
                Spacer()
                Button("Отмена") { files.replacement = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Заменить", role: .destructive) { files.replace(transfer) }
                    .disabled(files.busy)
            }
        }
        .padding(12)
        .background(colors.selection)
    }

    private var heading: some View {
        Text("Файлы")
            .font(.system(size: 29, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
            .fixedSize()
    }

    @ViewBuilder private var actions: some View {
        if files.path != nil {
            ViewThatFits(in: .horizontal) {
                fileActions
                fileActions.labelStyle(.iconOnly)
            }
            .disabled(blocked)
        }
    }

    private var fileActions: some View {
        let folder = files.selected?.kind == .directory
        let regular = files.selected?.kind == .file
        return HStack(spacing: 8) {
            Menu {
                Button("Новый файл…", systemImage: "doc.badge.plus") { files.present(.createFile) }
                Button("Новая папка…", systemImage: "folder.badge.plus") { files.present(.createFolder) }
            } label: {
                Label("Создать", systemImage: "plus")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 7)
                    .frame(minHeight: 30)
            }
            .menuStyle(.borderlessButton)
            .padding(.horizontal, 5)
            .background(colors.raised, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(colors.border).allowsHitTesting(false))
            .help("Создать файл или папку")
            Button(folder ? "Открыть папку" : "Изменить", systemImage: folder ? "folder" : "square.and.pencil") {
                if let file = files.selected { files.open(file) }
            }
            .disabled(!folder && !regular)
            .help(folder ? "Открыть выбранную папку" : "Редактировать текст UTF-8 до 1 МиБ")
            Button("Удалить…", systemImage: "trash") {
                if let file = files.selected { files.present(.remove(file)) }
            }
            .labelStyle(.iconOnly)
            .disabled(!folder && !regular)
            .help("Удалить файл или пустую папку")
            Divider().frame(height: 18).padding(.horizontal, 2)
            Button("Скачать…", systemImage: "arrow.down.to.line") {
                if let file = files.selected { chooseLocalItem(for: file) }
            }
            .disabled(!regular)
            .help("Скачать выбранный файл на Mac")
            Button("Загрузить…", systemImage: "arrow.up.to.line") { chooseLocalItem() }
                .buttonStyle(DashboardActionStyle(colors: colors, prominent: true))
                .help("Загрузить файл с Mac в текущую папку")
        }
        .buttonStyle(DashboardActionStyle(colors: colors))
        .fixedSize()
    }

    private func locationBar(_ path: String) -> some View {
        HStack(spacing: 10) {
            Button("На уровень выше", systemImage: "arrow.up") { files.browse(SFTPClient.parent(of: path)) }
                .help("На уровень выше")
                .disabled(path == "/")
            Image(systemName: "folder.fill")
                .foregroundStyle(colors.marker)
                .accessibilityHidden(true)
            Text(verbatim: path)
                .font(.body.monospaced())
                .lineLimit(1).truncationMode(.head)
                .textSelection(.enabled)
                .help(path)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Обновить папку", systemImage: "arrow.clockwise") { files.browse(path) }
                .help("Обновить папку")
        }
        .buttonStyle(DashboardActionStyle(colors: colors))
        .labelStyle(.iconOnly)
        .disabled(blocked)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(LinearGradient(colors: [colors.surfaceTop, colors.surfaceBottom],
                                   startPoint: .top, endPoint: .bottom))
    }

    private func rowColor(_ entry: RemoteFile) -> Color {
        files.selection == entry.id ? Color(nsColor: .alternateSelectedControlTextColor) : colors.text
    }

    private var fileTable: some View {
        Table(files.entries, selection: $files.selection) {
            TableColumn("Имя") { entry in
                Label(entry.name, systemImage: symbol(entry.kind))
                    .fontWeight(entry.kind == .directory ? .medium : .regular)
                    .lineLimit(1).truncationMode(.middle).help(entry.name)
                    .frame(minHeight: 28)
                    .foregroundStyle(rowColor(entry))
            }
            .width(min: 110, ideal: 166)
            TableColumn("Размер") { entry in
                Text(entry.kind == .file ? entry.size.map(bytes) ?? "—" : "—")
                    .monospacedDigit().lineLimit(1).foregroundStyle(rowColor(entry))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 65, ideal: 72, max: 94)
            TableColumn("Изменён") { entry in
                Text(entry.modifiedAt?.formatted(date: .numeric, time: .shortened) ?? "—")
                    .monospacedDigit().lineLimit(1).foregroundStyle(rowColor(entry))
            }
            .width(min: 105, ideal: 126, max: 165)
        }
        .contextMenu(forSelectionType: Data.self, menu: { ids in
            if let id = ids.first, ids.count == 1, let file = files.entries.first(where: { $0.id == id }) {
                if file.kind == .directory {
                    Button("Открыть папку", systemImage: "folder") { openItem(ids) }
                } else if file.kind == .file {
                    Button("Изменить…", systemImage: "square.and.pencil") { openItem(ids) }
                    Button("Скачать…", systemImage: "arrow.down.to.line") { chooseLocalItem(for: file) }
                }
                if file.kind != .other {
                    Divider()
                    Button("Удалить…", systemImage: "trash", role: .destructive) { files.present(.remove(file)) }
                }
            }
        }, primaryAction: openItem)
        .onKeyPress(.return) {
            guard let file = files.selected, file.kind != .other, !blocked else { return .ignored }
            files.open(file)
            return .handled
        }
        .overlay {
            if files.entries.isEmpty && !files.busy {
                Label("Папка пуста", systemImage: "folder")
                    .foregroundStyle(colors.secondary).allowsHitTesting(false)
            }
        }
        .scrollContentBackground(.hidden)
        .disabled(blocked)
    }

    private func openItem(_ ids: Set<Data>) {
        guard ids.count == 1, !blocked, let file = files.entries.first(where: { $0.id == ids.first }) else { return }
        files.open(file)
    }

    private var statusBar: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let transfer = files.activeTransfer {
                HStack(spacing: 8) {
                    let uploading = transfer.direction == .upload
                    Image(systemName: uploading ? "arrow.up.circle" : "arrow.down.circle")
                        .foregroundStyle(colors.marker).accessibilityHidden(true)
                    Text(uploading ? "На сервер" : "На Mac").fontWeight(.medium)
                    Text(verbatim: transfer.name)
                        .lineLimit(1).truncationMode(.middle).help(transfer.name)
                    Spacer(minLength: 0)
                    if let progress = files.progress {
                        Text("\(bytes(progress.done)) / \(bytes(progress.total))")
                            .monospacedDigit().fixedSize()
                    }
                }
                .accessibilityElement(children: .combine)
                if let progress = files.progress, progress.total > 0 {
                    ProgressView(value: Double(progress.done), total: Double(progress.total))
                        .accessibilityLabel("Передача файла")
                } else {
                    ProgressView().progressViewStyle(.linear).accessibilityLabel("Подготовка файла")
                }
            } else if files.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Получаю данные…")
                }
            } else {
                if let message = files.message {
                    Label(message, systemImage: "checkmark.circle")
                        .foregroundStyle(colors.success)
                        .lineLimit(2).truncationMode(.middle).help(message)
                }
                if let error = files.errorMessage {
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundStyle(colors.error).textSelection(.enabled)
                        .lineLimit(3).help(error)
                }
                if files.message == nil && files.errorMessage == nil {
                    HStack {
                        Label("SFTP", systemImage: "lock.shield").help("SFTP по открытому SSH-сеансу")
                        Spacer()
                        Text("Объектов \(files.entries.count)").monospacedDigit()
                    }
                }
            }
        }
        .font(.callout)
        .foregroundStyle(colors.secondary)
        .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
        .padding(.horizontal, 14).padding(.vertical, 9)
    }

    private func chooseLocalItem(for file: RemoteFile? = nil) {
        guard !blocked, let path = files.path, let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        // Configure a fresh panel before presenting it, including the first download in this session.
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = file != nil
        panel.canChooseFiles = file == nil
        panel.canCreateDirectories = file != nil
        if let file {
            panel.message = "Выберите папку на Mac для файла «\(file.name)»."
            panel.prompt = "Скачать сюда"
        } else {
            panel.message = "Выберите файл для загрузки на сервер в \(path)."
            panel.prompt = "Загрузить"
        }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url, files.path == path else { return }
            if let file {
                files.chooseDownload(url, file: file)
            } else {
                files.chooseUpload(url)
            }
        }
    }

    private func symbol(_ kind: RemoteFile.Kind) -> String {
        switch kind {
        case .file: "doc"
        case .directory: "folder.fill"
        case .other: "questionmark.square"
        }
    }

    private func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .binary)
    }
}

private struct RemoteFileForm: View {
    let files: ServerFiles
    let operation: ServerFiles.Operation
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var text: String
    @State private var cursor = "Стр. 1 · Стлб. 1"
    @State private var findRequest = 0
    @State private var confirmDiscard = false
    @FocusState private var nameFocused: Bool

    init(files: ServerFiles, operation: ServerFiles.Operation) {
        self.files = files
        self.operation = operation
        if case .edit(let document) = operation.kind {
            _text = State(initialValue: document.text)
        } else {
            _text = State(initialValue: "")
        }
    }

    private var colors: DashboardColors { DashboardColors(scheme) }

    private var title: String {
        switch operation.kind {
        case .createFolder: "Новая папка"
        case .createFile: "Новый файл"
        case .edit: "Изменить файл"
        case .remove(let file): file.kind == .directory ? "Удалить папку?" : "Удалить файл?"
        }
    }

    private var symbol: String {
        switch operation.kind {
        case .createFolder: "folder.badge.plus"
        case .createFile: "doc.badge.plus"
        case .edit: "square.and.pencil"
        case .remove: "trash"
        }
    }

    private var target: String {
        switch operation.kind {
        case .edit(let document): SFTPClient.join(operation.folder, document.file.name)
        case .remove(let file): SFTPClient.join(operation.folder, file.name)
        case .createFolder, .createFile: operation.folder
        }
    }

    private var creating: Bool {
        switch operation.kind {
        case .createFolder, .createFile: true
        default: false
        }
    }

    private var editingText: Bool {
        switch operation.kind {
        case .edit, .createFile: true
        default: false
        }
    }

    private var removing: Bool {
        if case .remove = operation.kind { return true }
        return false
    }

    private var modified: Bool {
        if case .edit(let document) = operation.kind {
            return !text.utf8.elementsEqual(document.text.utf8)
        }
        return !text.isEmpty
    }

    private var issue: String? {
        if creating && !name.isEmpty {
            if name.utf8.count > 255 { return "Для имени доступно до 255 байт UTF-8." }
            if !SFTPClient.validNewName(name) { return SFTPError.invalidName.errorDescription }
            let id = Data(name.utf8)
            if files.entries.contains(where: { $0.id == id }) { return SFTPError.alreadyExists.errorDescription }
        }
        if text.utf8.count > SFTPClient.textLimit { return SFTPError.textTooLarge.errorDescription }
        if text.utf8.contains(0) { return SFTPError.invalidText.errorDescription }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.title2).foregroundStyle(removing ? colors.error : colors.marker)
                    .frame(width: 40, height: 40)
                    .background(removing ? colors.error.opacity(0.13) : colors.selection,
                                in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.title2.weight(.semibold))
                    Text("SFTP · root").font(.callout.monospaced()).foregroundStyle(colors.secondary)
                }
            }
            Text(verbatim: target)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 9).padding(.horizontal, 11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(colors.raised, in: RoundedRectangle(cornerRadius: 7))
            if creating {
                TextField(editingText ? "Имя файла" : "Имя папки", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
                    .disabled(files.busy)
            }
            if editingText {
                VStack(spacing: 7) {
                    CodeEditor(text: $text, cursor: $cursor, findRequest: findRequest, editable: !files.busy)
                        .accessibilityLabel("Содержимое файла")
                        .frame(minHeight: 140, idealHeight: 226, maxHeight: 460)
                        .background(colors.panel)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(colors.border).allowsHitTesting(false))
                    HStack {
                        Button("Найти", systemImage: "magnifyingglass") { findRequest += 1 }
                            .buttonStyle(.borderless).keyboardShortcut("f", modifiers: .command)
                            .help("Найти в файле (⌘F)")
                        Text(cursor).monospacedDigit()
                        Spacer()
                        Text("UTF-8")
                        Text("\(text.utf8.count.formatted()) / \(SFTPClient.textLimit.formatted()) байт")
                            .monospacedDigit()
                    }
                    .font(.caption).foregroundStyle(colors.secondary)
                }
            }
            if case .remove(let file) = operation.kind {
                Text(file.kind == .directory
                     ? "Сервер удалит только пустую папку. Вложенные файлы останутся на месте."
                     : "Файл будет удалён с сервера без перемещения в корзину. Это действие нельзя отменить.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let warning = issue ?? files.errorMessage {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(colors.error)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Divider()
            HStack {
                if files.busy { ProgressView("Выполняется…").controlSize(.small) }
                Spacer()
                Button("Отмена") {
                    if modified { confirmDiscard = true } else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                if removing {
                    Button("Удалить", role: .destructive, action: submit)
                } else if editingText {
                    Button(creating ? "Создать" : "Сохранить", action: submit)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(issue != nil || (creating ? name.isEmpty : !modified))
                } else {
                    Button("Создать", action: submit)
                        .keyboardShortcut(.defaultAction)
                        .disabled(name.isEmpty || issue != nil)
                }
            }
            .disabled(files.busy)
        }
        .frame(width: editingText ? 570 : 422)
        .padding(22)
        .interactiveDismissDisabled(files.busy || modified)
        .onAppear { nameFocused = creating }
        .confirmationDialog("Закрыть без сохранения?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Не сохранять", role: .destructive) { dismiss() }
            Button("Продолжить редактирование", role: .cancel) {}
        }
    }

    private func submit() {
        files.apply(operation, name: name, text: text)
    }
}

// Keep punctuation and whitespace literal for source and configuration files.
private struct CodeEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var cursor: String
    let findRequest: Int
    let editable: Bool

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, cursor: $cursor) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        scroll.drawsBackground = false
        editor.drawsBackground = false
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.textContainerInset = NSSize(width: 8, height: 10)
        editor.isRichText = false
        editor.allowsUndo = true
        editor.usesFindBar = true
        editor.isIncrementalSearchingEnabled = true
        editor.isAutomaticTextCompletionEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.string = text
        context.coordinator.highlight(editor)
        editor.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        editor.isEditable = editable
        if context.coordinator.lastRequest != findRequest {
            context.coordinator.lastRequest = findRequest
            editor.window?.makeFirstResponder(editor)
            let sender = NSMenuItem()
            sender.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
            editor.performTextFinderAction(sender)
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let text: Binding<String>

        let cursor: Binding<String>
        var lastRequest = 0

        init(text: Binding<String>, cursor: Binding<String>) {
            self.text = text
            self.cursor = cursor
        }

        // Temporary layout attributes never reach the file or the undo stack.
        private static let token = try? NSRegularExpression(
            pattern: #"(//[^\r\n]*|#[^\r\n]*)|("[^"\r\n]*"|'[^'\r\n]*')|\b(function|return|const|let|var|class|def|import|if|else|for|while|try|catch|true|false|null|None|server|location|listen|include)\b|\b[0-9]+(?:\.[0-9]+)?\b"#
        )

        func highlight(_ editor: NSTextView) {
            guard let layout = editor.layoutManager, let token = Self.token else { return }
            let source = editor.string
            let range = NSRange(location: 0, length: source.utf16.count)
            layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
            guard range.length <= 131_072 else { return }
            for result in token.matches(in: source, range: range) {
                let color: NSColor
                if result.range(at: 1).location != NSNotFound { color = .secondaryLabelColor }
                else if result.range(at: 2).location != NSNotFound { color = .systemGreen }
                else if result.range(at: 3).location != NSNotFound { color = .systemPurple }
                else { color = .systemOrange }
                layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: result.range)
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            let index = editor.selectedRange().location
            let source = editor.string as NSString
            guard index <= source.length else { return }
            let before = source.substring(to: index)
            let line = before.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 }
            let column = before.reversed().prefix { !$0.isNewline }.count + 1
            cursor.wrappedValue = "Стр. \(line) · Стлб. \(column)"
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            text.wrappedValue = editor.string
            highlight(editor)
        }
    }
}
