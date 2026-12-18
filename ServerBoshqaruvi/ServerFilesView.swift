import AppKit
import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class ServerFiles {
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

    func openSelected() {
        guard let path, let selected, selected.kind == .directory else { return }
        browse(SFTPClient.join(path, selected.name))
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
        .onAppear { if files.path == nil { files.browse(".") } }
        .onDisappear { files.replacement = nil }
    }

    private var blocked: Bool { files.busy || files.replacement != nil }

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
            HStack(spacing: 8) {
                Button("Открыть папку", systemImage: "folder", action: files.openSelected)
                    .disabled(files.selected?.kind != .directory)
                Button("Скачать…", systemImage: "arrow.down.to.line") {
                    if let file = files.selected { chooseLocalItem(for: file) }
                }
                .disabled(files.selected?.kind != .file)
                .help("Скачать выбранный файл на Mac")
                Button("Загрузить…", systemImage: "arrow.up.to.line") { chooseLocalItem() }
                    .buttonStyle(DashboardActionStyle(colors: colors, prominent: true))
                    .help("Загрузить файл с Mac в текущую папку")
            }
            .buttonStyle(DashboardActionStyle(colors: colors))
            .disabled(blocked)
            .fixedSize()
        }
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
                    Button("Открыть папку") { openFolder(ids) }
                } else if file.kind == .file {
                    Button("Скачать…") { chooseLocalItem(for: file) }
                }
            }
        }, primaryAction: openFolder)
        .onKeyPress(.return) {
            guard files.selected?.kind == .directory, !blocked else { return .ignored }
            files.openSelected()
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

    private func openFolder(_ ids: Set<Data>) {
        guard ids.count == 1, !blocked else { return }
        files.selection = ids.first
        files.openSelected()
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
