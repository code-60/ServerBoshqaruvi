import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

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
    private(set) var activeTransferName: String?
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
        run { sftp in try await self.send(transfer, replacing: true, using: sftp) }
    }

    func selectionFailed(_ error: Error) {
        if (error as? CocoaError)?.code != .userCancelled { errorMessage = error.localizedDescription }
    }

    func close() {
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
        activeTransferName = transfer.name
        defer { activeTransferName = nil }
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
    private enum Picker { case upload, download(RemoteFile) }

    @Bindable var files: ServerFiles
    @Environment(\.colorScheme) private var scheme
    @State private var picker: Picker = .upload
    @State private var showPicker = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Файлы")
                .font(.system(size: 28, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if let path = files.path {
                HStack {
                    Button("На уровень выше", systemImage: "arrow.up") { files.browse(SFTPClient.parent(of: path)) }
                        .labelStyle(.iconOnly)
                        .help("На уровень выше")
                        .disabled(files.busy || path == "/")
                    Text(path).font(.body.monospaced()).textSelection(.enabled)
                        .lineLimit(1).truncationMode(.head).help(path)
                    Spacer()
                    Button("Обновить папку", systemImage: "arrow.clockwise") { files.browse(path) }
                        .labelStyle(.iconOnly)
                        .help("Обновить папку")
                        .disabled(files.busy)
                }
                HStack {
                    Button("Загрузить…", systemImage: "square.and.arrow.up") {
                        picker = .upload
                        showPicker = true
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Скачать…", systemImage: "square.and.arrow.down") {
                        guard let file = files.selected else { return }
                        picker = .download(file)
                        showPicker = true
                    }
                    .disabled(files.selected?.kind != .file)
                    Button("Открыть папку", systemImage: "folder", action: files.openSelected)
                        .disabled(files.selected?.kind != .directory)
                }
                .disabled(files.busy)
            } else if !files.busy {
                Button("Повторить загрузку папки") { files.browse(".") }
            }

            if let progress = files.progress {
                ProgressView(value: Double(progress.done), total: Double(max(1, progress.total))) {
                    Text("\(bytes(progress.done)) / \(bytes(progress.total))")
                }
            } else if files.busy {
                ProgressView().controlSize(.small)
            }
            if let message = files.message { Label(message, systemImage: "checkmark.circle").foregroundStyle(.teal) }
            if let error = files.errorMessage { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red) }

            Table(files.entries, selection: $files.selection) {
                TableColumn("Имя") { entry in
                    Label(entry.name, systemImage: symbol(entry.kind))
                        .lineLimit(1).truncationMode(.middle).help(entry.name)
                }
                .width(min: 110, ideal: 230)
                TableColumn("Размер") { entry in
                    Text(entry.kind == .file ? entry.size.map(bytes) ?? "—" : "—")
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 65, ideal: 88, max: 110)
                TableColumn("Изменён") { entry in
                    Text(entry.modifiedAt?.formatted(date: .numeric, time: .shortened) ?? "—")
                        .monospacedDigit().lineLimit(1)
                }
                .width(min: 105, ideal: 142, max: 185)
            }
            .contextMenu(forSelectionType: Data.self, menu: { _ in
                if files.selected?.kind == .directory {
                    Button("Открыть папку", action: files.openSelected)
                }
            }, primaryAction: { entries in
                guard entries.count == 1, !files.busy else { return }
                files.selection = entries.first
                files.openSelected()
            })
            .onKeyPress(.return) {
                guard files.selected?.kind == .directory, !files.busy else { return .ignored }
                files.openSelected()
                return .handled
            }
            .overlay {
                if files.path != nil && files.entries.isEmpty && !files.busy {
                    Text("Папка пуста").foregroundStyle(.secondary).allowsHitTesting(false)
                }
            }
            .scrollContentBackground(.hidden)
            .background(DashboardColors(scheme).panel, in: RoundedRectangle(cornerRadius: 12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DashboardColors(scheme).border).allowsHitTesting(false))
            .disabled(files.busy)
            Text("SFTP · SSH-сессия").font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { if files.path == nil { files.browse(".") } }
        .fileImporter(isPresented: $showPicker, allowedContentTypes: pickerTypes) { result in
            switch result {
            case .success(let url):
                switch picker {
                case .upload: files.chooseUpload(url)
                case .download(let entry): files.chooseDownload(url, file: entry)
                }
            case .failure(let error):
                files.selectionFailed(error)
            }
        }
        .alert(item: $files.replacement) { transfer in
            Alert(
                title: Text("Заменить существующий файл?"),
                message: Text(transfer.name),
                primaryButton: .destructive(Text("Заменить")) { files.replace(transfer) },
                secondaryButton: .cancel(Text("Отмена"))
            )
        }
    }

    private var pickerTypes: [UTType] {
        switch picker {
        case .upload: [.data]
        case .download: [.folder]
        }
    }

    private func symbol(_ kind: RemoteFile.Kind) -> String {
        switch kind {
        case .file: "doc"
        case .directory: "folder"
        case .other: "questionmark.square"
        }
    }

    private func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .binary)
    }
}
