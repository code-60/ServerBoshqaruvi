// swiftc -swift-version 6 ServerBoshqaruvi/{ServerCatalog,SSHPasswordFile}.swift Tests/PasswordFileTests.swift -o <test>
import CryptoKit
import Foundation

@main
enum PasswordFileTests {
    enum Fail: Error { case unexpectedAccess }

    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "sb-test-" + UUID().uuidString)
        let id = UUID()
        let files = SSHPasswordFile(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try await exercise(files, directory: directory, id: id)
        } catch {
            try await files.forget(id: id)
            throw error
        }
        try await files.forget(id: id)
        print("PASS · encrypted file, binding, replacement, export, re-open, corruption, revocation, catalog")
    }

    @MainActor
    private static func exercise(_ files: SSHPasswordFile, directory: URL, id: UUID) async throws {
        let host = "local.test:22"
        let fingerprint = "SHA256:" + UUID().uuidString
        let password = "  " + UUID().uuidString + " € Кирилл 🔒  "
        let local = directory.appending(path: id.uuidString + ".sbpass")
        let copy = directory.appending(path: "copy.sbpass")
        let bad = directory.appending(path: "bad.sbpass")
        let reopened = SSHPasswordFile(directory: directory)
        func denied(_ endpoint: String, _ key: String, _ file: URL? = nil, _ account: UUID? = nil) async throws {
            do {
                _ = try await reopened.load(id: account ?? id, endpoint: endpoint, fingerprint: key, from: file)
            } catch {
                precondition(!error.localizedDescription.contains(password))
                return
            }
            throw Fail.unexpectedAccess
        }
        let absent = await files.contains(id)
        precondition(!absent)
        try await denied(host, fingerprint)
        try await files.save(password: password, id: id, endpoint: host, fingerprint: fingerprint)
        let present = await files.contains(id)
        precondition(present)
        let bytes = try Data(contentsOf: local)
        let attributes = try FileManager.default.attributesOfItem(atPath: local.path)
        precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        for value in [password, host, fingerprint, id.uuidString] {
            precondition(bytes.range(of: Data(value.utf8)) == nil)
        }
        try await files.copy(id: id, to: copy)
        let exported = try Data(contentsOf: copy)
        precondition(bytes == exported)
        let exportedAttributes = try FileManager.default.attributesOfItem(atPath: copy.path)
        precondition((exportedAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let restored = try await reopened.load(id: id, endpoint: host, fingerprint: fingerprint)
        let imported = try await reopened.load(id: id, endpoint: host.uppercased(), fingerprint: fingerprint, from: copy)
        precondition(restored == password && imported == password)
        try await denied("other.test:22", fingerprint)
        try await denied("local.test:23", fingerprint)
        try await denied(host, fingerprint + ".")
        try await denied(host, "")
        try await denied(host, fingerprint, copy, UUID())

        var corrupt = bytes
        corrupt[corrupt.count - 1] ^= 1
        for sample in [corrupt, bytes.prefix(8), Data(repeating: 1, count: 17_000)] {
            try sample.write(to: bad)
            try await denied(host, fingerprint, bad)
        }
        let link = directory.appending(path: "linked.sbpass")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: local)
        try await denied(host, fingerprint, link)
        try await denied(host, fingerprint, directory)

        let catalog = ServerCatalog(fileURL: directory.appending(path: "catalog.json"))
        try catalog.save(Server(id: id, name: "Local", address: "local.test"))
        let json = try catalog.exportData()
        for value in [password, fingerprint, "sbpass", "password", "credential"] {
            precondition(json.range(of: Data(value.utf8)) == nil)
        }
        let replacement = UUID().uuidString
        try await files.save(password: replacement, id: id, endpoint: host, fingerprint: fingerprint)
        try await denied(host, fingerprint, copy)
        let current = try await reopened.load(id: id, endpoint: host, fingerprint: fingerprint)
        precondition(current == replacement)
        try await files.copy(id: id, to: copy)
        try await files.forget(id: id)
        let remaining = await reopened.contains(id)
        precondition(!remaining)
        try await denied(host, fingerprint, copy)
        try await denied(host, fingerprint)
    }
}
