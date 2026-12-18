import CryptoKit
import Foundation
import Security

/// Only encrypted files leave the sandbox. Access to the key is local to this Mac.
actor SSHPasswordFile {
    static let local = SSHPasswordFile(
        directory: URL.applicationSupportDirectory.appending(path: "ServerBoshqaruvi/SSHPasswords")
    )

    private let directory: URL
    private static let header = Data("SBPASS\u{1}".utf8)
    private static let limit = 16_384

    init(directory: URL) {
        self.directory = directory
    }

    private func file(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString + ".sbpass")
    }

    func contains(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: file(id).path)
    }

    private enum Failure: LocalizedError {
        case invalid, key, missing, storage

        var errorDescription: String? {
            switch self {
            case .invalid: "Файл повреждён или предназначен для другого подключения. Введите пароль вручную."
            case .key: "Не удалось получить доступ к Связке ключей на этом Mac."
            case .missing: "На этом Mac нет ключа от файла. Введите пароль вручную."
            case .storage: "Не удалось сохранить или удалить файл пароля. Проверьте доступ к папке."
            }
        }
    }

    private func context(_ id: UUID, _ endpoint: String, _ fingerprint: String) throws -> Data {
        guard !endpoint.isEmpty, !fingerprint.isEmpty else { throw Failure.invalid }
        return Self.header + Data([id.uuidString, "root", endpoint.lowercased(), fingerprint]
            .joined(separator: "\u{0}").utf8)
    }

    // The file never supplies the account or a Keychain query.
    private func query(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "uz.serverboshqaruvi.mac.ssh-file.v1",
            kSecAttrAccount as String: id.uuidString,
            kSecAttrSynchronizable as String: false
        ]
    }

    private func key(_ id: UUID) throws -> SymmetricKey {
        var attributes = query(id)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &item)
        if status == errSecItemNotFound { throw Failure.missing }
        guard status == errSecSuccess, let bytes = item as? Data, bytes.count == 32 else { throw Failure.key }
        return SymmetricKey(data: bytes)
    }

    private func replaceKey(_ key: SymmetricKey, for id: UUID) throws {
        let attributes = query(id)
        let value = [kSecValueData as String: key.withUnsafeBytes { Data($0) }]
        let status = SecItemUpdate(attributes as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            var item = attributes
            item[kSecAttrLabel as String] = "ServerBoshqaruvi · Ключ файла SSH"
            item[kSecValueData as String] = value[kSecValueData as String]
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Failure.key }
        } else if status != errSecSuccess {
            throw Failure.key
        }
    }

    func save(password: String, id: UUID, endpoint: String, fingerprint: String) throws {
        let binding = try context(id, endpoint, fingerprint)
        guard !password.isEmpty, password.utf8.count <= Self.limit - 64 else { throw Failure.invalid }
        let key = SymmetricKey(size: .bits256)
        let box = try AES.GCM.seal(Data(password.utf8), using: key, authenticating: binding)
        guard let combined = box.combined else { throw Failure.invalid }
        let target = file(id)
        let manager = FileManager.default
        let staged = directory.appending(path: UUID().uuidString + ".tmp")
        defer { try? manager.removeItem(at: staged) }
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            try (Self.header + combined).write(to: staged, options: .withoutOverwriting)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
            try Task.checkCancellation()
            // Commit the encrypted file before rotating its key. Keep the previous
            // file in staging until Keychain accepts the replacement.
            let existing = contains(id)
            if existing {
                let type = try manager.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType
                guard type == .typeRegular else { throw Failure.storage }
            }
            let flags = UInt32(existing ? RENAME_SWAP : RENAME_EXCL)
            guard renamex_np(staged.path, target.path, flags) == 0 else { throw Failure.storage }
            do {
                try replaceKey(key, for: id)
            } catch {
                if existing {
                    guard rename(staged.path, target.path) == 0 else { throw Failure.storage }
                } else {
                    guard unlink(target.path) == 0 else { throw Failure.storage }
                }
                throw error
            }
        } catch let error as Failure {
            throw error
        } catch {
            throw Failure.storage
        }
    }

    private func encryptedBytes(_ url: URL) throws -> Data {
        guard url.isFileURL else { throw Failure.invalid }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > Self.header.count + 28, info.st_size <= Self.limit,
              let data = try? handle.read(upToCount: Self.limit + 1),
              data.count == info.st_size, data.starts(with: Self.header) else { throw Failure.invalid }
        return data
    }

    func load(id: UUID, endpoint: String, fingerprint: String, from source: URL? = nil) throws -> String {
        let binding = try context(id, endpoint, fingerprint)
        let access = source?.startAccessingSecurityScopedResource() == true
        defer { if access { source?.stopAccessingSecurityScopedResource() } }
        let data = try encryptedBytes(source ?? file(id))
        let key = try key(id)
        do {
            let box = try AES.GCM.SealedBox(combined: data.dropFirst(Self.header.count))
            var bytes = try AES.GCM.open(box, using: key, authenticating: binding)
            defer { bytes.resetBytes(in: bytes.indices) }
            guard let password = String(data: bytes, encoding: .utf8), !password.isEmpty else { throw Failure.invalid }
            return password
        } catch {
            throw Failure.invalid
        }
    }

    func copy(id: UUID, to destination: URL) throws {
        let access = destination.startAccessingSecurityScopedResource()
        defer { if access { destination.stopAccessingSecurityScopedResource() } }
        let data = try encryptedBytes(file(id))
        do {
            try data.write(to: destination, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch {
            throw Failure.storage
        }
    }

    func forget(id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.key }
        if unlink(file(id).path) != 0 && errno != ENOENT { throw Failure.storage }
    }
}
