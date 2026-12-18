import Darwin
import Foundation
import NIOCore
import NIOSSH

struct RemoteFile: Identifiable, Sendable {
    enum Kind: Sendable { case file, directory, other }

    var id: Data { Data(name.utf8) }
    let name: String
    let kind: Kind
    let size: UInt64?
    let modifiedAt: Date?
}

struct SFTPClient: Sendable {
    let channel: Channel
    let atomicReplace: Bool
    private static let chunkSize = 32_768

    var isActive: Bool { channel.isActive }

    static func open(on parent: Channel) async throws -> SFTPClient {
        let loop = parent.eventLoop
        let ready = loop.makePromise(of: SFTPClient.self)
        let timeout = loop.scheduleTask(in: .seconds(12)) { ready.fail(SFTPError.timedOut) }
        defer { timeout.cancel() }

        loop.execute {
            do {
                let ssh = try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                let child = loop.makePromise(of: Channel.self)
                ssh.createChannel(child) { channel, _ in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(SFTPChannelHandler(ready: ready))
                    }
                }
                child.futureResult.whenComplete { outcome in
                    switch outcome {
                    case .success(let channel):
                        ready.futureResult.whenFailure { _ in channel.close(promise: nil) }
                    case .failure:
                        ready.fail(SFTPError.unavailable)
                    }
                }
            } catch {
                ready.fail(SFTPError.closed)
            }
        }
        return try await withTaskCancellationHandler {
            try await ready.futureResult.get()
        } onCancel: {
            ready.fail(CancellationError())
        }
    }

    func close() {
        channel.close(promise: nil)
    }

    func directory(_ path: String) async throws -> (path: String, files: [RemoteFile]) {
        var canonical = try await request(.realPath) { $0.writeSFTPString(path) }
        try canonical.require(.name)
        guard canonical.payload.readInteger(as: UInt32.self) == 1 else { throw SFTPError.invalidReply }
        let absolutePath = try canonical.payload.readSFTPString()
        guard absolutePath.hasPrefix("/"), !absolutePath.contains("\0") else { throw SFTPError.invalidReply }

        var reply = try await request(.openDirectory) { $0.writeSFTPString(absolutePath) }
        try reply.require(.handle)
        let handle = try reply.payload.readSFTPBytes()
        do {
            var files: [RemoteFile] = []
            var seen: Set<Data> = []
            while true {
                var reply = try await request(.readDirectory) { $0.writeSFTPBytes(handle) }
                if reply.type == .status, try reply.status() == 1 { break }
                try reply.require(.name)
                guard let count: UInt32 = reply.payload.readInteger(), count > 0,
                      count <= reply.payload.readableBytes / 12 else { throw SFTPError.invalidReply }
                for _ in 0..<count {
                    let bytes = try reply.payload.readSFTPBytes()
                    _ = try reply.payload.readSFTPBytes() // Long-name field of SFTP v3.
                    let attributes = try SFTPAttributes(reading: &reply.payload)
                    guard let name = String(bytes: bytes.readableBytesView, encoding: .utf8),
                          Self.validName(name) else { continue }
                    let modified = attributes.modified.map { Date(timeIntervalSince1970: Double($0)) }
                    let entry = RemoteFile(name: name, kind: attributes.kind, size: attributes.size, modifiedAt: modified)
                    if seen.insert(entry.id).inserted { files.append(entry) }
                }
            }
            try await closeHandle(handle)
            return (absolutePath, files.sorted {
                if ($0.kind == .directory) != ($1.kind == .directory) { return $0.kind == .directory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            })
        } catch {
            try? await closeHandle(handle)
            throw error
        }
    }

    func fileExists(_ path: String) async throws -> Bool {
        try await attributes(at: path) != nil
    }

    func upload(
        _ source: URL,
        to destination: String,
        replacing: Bool,
        progress: @Sendable (UInt64, UInt64) async -> Void
    ) async throws {
        // The same URL can be selected again after an edit, or reused after a replacement prompt.
        var currentSource = source
        currentSource.removeAllCachedResourceValues()
        let sourceInfo = try currentSource.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard sourceInfo.isRegularFile == true, let size = sourceInfo.fileSize, size >= 0 else {
            throw SFTPError.unsupportedFile
        }
        let original = try await attributes(at: destination)
        if let original {
            guard replacing else { throw SFTPError.alreadyExists }
            guard atomicReplace, original.kind == .file,
                  original.mode != nil, original.owner != nil, original.group != nil else {
                throw SFTPError.replacementUnavailable
            }
        }

        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        let temporary = Self.join(Self.parent(of: destination), ".serverboshqaruvi-\(UUID().uuidString).part")
        let handle = try await openFile(temporary, flags: 0x2 | 0x8 | 0x20) // WRITE | CREATE | EXCLUSIVE

        do {
            do {
                var sent: UInt64 = 0
                await progress(sent, UInt64(size))
                while let bytes = try file.read(upToCount: Self.chunkSize), !bytes.isEmpty {
                    let offset = sent
                    let reply = try await request(.write) {
                        $0.writeSFTPBytes(handle)
                        $0.writeInteger(offset)
                        $0.writeSFTPBytes(ByteBuffer(bytes: bytes))
                    }
                    try reply.requireSuccess()
                    sent += UInt64(bytes.count)
                    await progress(sent, UInt64(size))
                }
                guard sent == UInt64(size) else { throw SFTPError.changedFile }
                if let original { try await copyOwnershipAndMode(original, to: handle) }
                try await closeHandle(handle)
            } catch {
                try? await closeHandle(handle)
                throw error
            }

            guard try await attributes(at: destination) == original else { throw SFTPError.changedFile }
            try Task.checkCancellation()
            let result = try await request(original == nil ? .rename : .extended) { payload in
                if original != nil { payload.writeSFTPString("posix-rename@openssh.com") }
                payload.writeSFTPString(temporary)
                payload.writeSFTPString(destination)
            }
            try result.requireSuccess()
        } catch {
            if let cleanup = try? await request(.remove, ignoringCancellation: true, {
                $0.writeSFTPString(temporary)
            }) {
                try? cleanup.requireSuccess()
            }
            throw error
        }
    }

    func download(
        _ source: String,
        to destination: URL,
        replacing: Bool,
        progress: @Sendable (UInt64, UInt64) async -> Void
    ) async throws {
        guard let attributes = try await attributes(at: source), attributes.kind == .file,
              let size = attributes.size else { throw SFTPError.unsupportedFile }
        let temporary = destination.deletingLastPathComponent()
            .appending(path: ".serverboshqaruvi-\(UUID().uuidString).part")
        let descriptor = Darwin.open(temporary.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? file.close()
            try? FileManager.default.removeItem(at: temporary)
        }

        let handle = try await openFile(source, flags: 0x1) // READ
        do {
            var received: UInt64 = 0
            await progress(received, size)
            while true {
                let offset = received
                var reply = try await request(.read) {
                    $0.writeSFTPBytes(handle)
                    $0.writeInteger(offset)
                    $0.writeInteger(UInt32(Self.chunkSize))
                }
                if reply.type == .status, try reply.status() == 1 { break }
                try reply.require(.data)
                let bytes = try reply.payload.readSFTPBytes()
                guard (1...Self.chunkSize).contains(bytes.readableBytes) else { throw SFTPError.invalidReply }
                received += UInt64(bytes.readableBytes)
                guard received <= size else { throw SFTPError.changedFile }
                try file.write(contentsOf: Data(bytes.readableBytesView))
                await progress(received, size)
            }
            guard received == size, try await self.attributes(at: source) == attributes else {
                throw SFTPError.changedFile
            }
            try await closeHandle(handle)
        } catch {
            try? await closeHandle(handle)
            throw error
        }
        try file.close()
        try Task.checkCancellation()
        if Darwin.renamex_np(temporary.path, destination.path, replacing ? 0 : UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            if code == EEXIST { throw SFTPError.alreadyExists }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    static func join(_ folder: String, _ name: String) -> String {
        (folder == "/" ? "" : folder) + "/" + name
    }

    static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    private func attributes(at path: String) async throws -> SFTPAttributes? {
        var reply = try await request(.lstat) { $0.writeSFTPString(path) }
        if reply.type == .status, try reply.status() == 2 { return nil }
        try reply.require(.attributes)
        return try SFTPAttributes(reading: &reply.payload)
    }

    private func openFile(_ path: String, flags: UInt32) async throws -> ByteBuffer {
        var reply = try await request(.open) {
            $0.writeSFTPString(path)
            $0.writeInteger(flags)
            $0.writeInteger(UInt32(0)) // No attributes, use the server's defaults.
        }
        try reply.require(.handle)
        return try reply.payload.readSFTPBytes()
    }

    private func closeHandle(_ handle: ByteBuffer) async throws {
        let reply = try await request(.close, ignoringCancellation: true) { $0.writeSFTPBytes(handle) }
        try reply.requireSuccess()
    }

    private func copyOwnershipAndMode(_ attributes: SFTPAttributes, to handle: ByteBuffer) async throws {
        guard let owner = attributes.owner, let group = attributes.group, let mode = attributes.mode else {
            throw SFTPError.replacementUnavailable
        }
        let reply = try await request(.setHandleAttributes) {
            $0.writeSFTPBytes(handle)
            $0.writeInteger(UInt32(0x2 | 0x4))
            $0.writeInteger(owner)
            $0.writeInteger(group)
            $0.writeInteger(mode & 0o777)
        }
        try reply.requireSuccess()
    }

    private func request(
        _ type: SFTPMessage,
        ignoringCancellation: Bool = false,
        _ fill: (inout ByteBuffer) -> Void
    ) async throws -> SFTPReply {
        if !ignoringCancellation { try Task.checkCancellation() }
        var payload = ByteBuffer()
        fill(&payload)
        let request = payload
        return try await channel.eventLoop.flatSubmit {
            do {
                let handler = try channel.pipeline.syncOperations.handler(type: SFTPChannelHandler.self)
                return try handler.request(type, payload: request)
            } catch {
                return channel.eventLoop.makeFailedFuture(SFTPError.closed)
            }
        }.get()
    }
}

private struct SFTPAttributes: Equatable {
    var size: UInt64?
    var mode: UInt32?
    var owner: UInt32?
    var group: UInt32?
    var modified: UInt32?

    var kind: RemoteFile.Kind {
        switch (mode ?? 0) & 0o170000 {
        case 0o100000: .file
        case 0o040000: .directory
        default: .other
        }
    }

    init(reading payload: inout ByteBuffer) throws {
        let flags: UInt32 = try Self.readInteger(from: &payload)
        guard flags & ~0x8000_000F == 0 else { throw SFTPError.invalidReply }
        if flags & 0x1 != 0 { size = try Self.readInteger(from: &payload) }
        if flags & 0x2 != 0 {
            owner = try Self.readInteger(from: &payload)
            group = try Self.readInteger(from: &payload)
        }
        if flags & 0x4 != 0 { mode = try Self.readInteger(from: &payload) }
        if flags & 0x8 != 0 {
            _ = try Self.readInteger(from: &payload) as UInt32
            modified = try Self.readInteger(from: &payload)
        }
        if flags & 0x8000_0000 != 0 {
            let count: UInt32 = try Self.readInteger(from: &payload)
            guard count <= payload.readableBytes / 8 else { throw SFTPError.invalidReply }
            for _ in 0..<count {
                _ = try payload.readSFTPBytes()
                _ = try payload.readSFTPBytes()
            }
        }
    }

    private static func readInteger<T: FixedWidthInteger>(from payload: inout ByteBuffer) throws -> T {
        guard let value: T = payload.readInteger() else { throw SFTPError.invalidReply }
        return value
    }
}
