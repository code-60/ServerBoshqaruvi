// Invoked only by smoke.py against its disposable loopback fixture.
import Foundation

@main
enum Smoke {
    struct Failure: Error { let phase: String }
    static func check(_ value: Bool, _ phase: String) throws {
        if !value { throw Failure(phase: phase) }
    }

    static func main() async {
        do {
            guard let port = Int(CommandLine.arguments[1]), let password = readLine(), !password.isEmpty else {
                throw Failure(phase: "missing fixture")
            }
            let fingerprint = CommandLine.arguments[2]
            let dir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            let session = try await login(port, fingerprint, password, dir)
            defer { session.close() }
            try await exercise(session, dir)
        } catch {
            print("FAIL", (error as? Failure)?.phase ?? error.localizedDescription)
            exit(1)
        }
    }

    static func login(_ port: Int, _ fingerprint: String, _ password: String, _ dir: URL) async throws -> SSHConnection {
        let host = "127.0.0.1"
        let endpoint = "\(host):\(port)"
        let initial = try await SSHConnection.connect(address: host, port: port, password: password,
                                                      trustedFingerprint: fingerprint)
        initial.close()
        let id = UUID()
        let store = SSHPasswordFile(directory: dir.appending(path: "vault"))
        let session: SSHConnection
        do {
            try await store.save(password: password, id: id, endpoint: endpoint, fingerprint: fingerprint)
            let restored = try await store.load(id: id, endpoint: endpoint, fingerprint: fingerprint)
            session = try await SSHConnection.connect(address: host, port: port, password: restored,
                                                      trustedFingerprint: fingerprint)
        } catch {
            try await store.forget(id: id)
            throw error
        }
        try await store.forget(id: id)
        try check(!(await store.contains(id)), "saved login cleanup")
        print("PASS SSH password, encrypted file + Keychain, reconnect and forget")
        return session
    }

    static func exercise(_ session: SSHConnection, _ dir: URL) async throws {
        let overview = try await session.loadOverview()
        try check(overview.os.contains("Ubuntu 24.04") && overview.memoryTotal > 0 && !overview.disks.isEmpty
                  && overview.services.isSuperset(of: [.nginx, .mysql]), "overview")
        let sftp = try await session.openSFTP()
        defer { sftp.close() }
        let remote = "/root/smoke/пример.bin"
        let input = dir.appending(path: "input")
        let output = dir.appending(path: "output")
        for replacing in [false, true] {
            let bytes = Data(repeating: 0xA7, count: replacing ? 29 : 131_071)
            try bytes.write(to: input)
            try await sftp.upload(input, to: remote, replacing: replacing) { _, _ in }
            try await sftp.download(remote, to: output, replacing: replacing) { _, _ in }
            try check(try Data(contentsOf: output) == bytes, "SFTP roundtrip")
        }
        try check(try await sftp.directory("/root/smoke").files.count == 1, "temporary files")
        print("PASS overview and SFTP upload/download, replacement at same URL")

        let host = "smoke.example.test"
        _ = try await session.manage(.init(action: .createSite, name: host, mode: "8.3"))
        let sites = try await session.manage(.init(action: .sites))
        guard let site = sites.sites?.first(where: { $0.name == host }), site.managed, site.mode == "8.3" else {
            throw Failure(phase: "site inventory")
        }
        let ssl = try await session.manage(.init(action: .certificates))
        guard let cert = ssl.choices(for: host).first else { throw Failure(phase: "certificate selection") }
        _ = try await session.manage(.init(action: .attach, name: host, certificate: cert.name, certificateID: cert.id))
        let linked = try await session.manage(.init(action: .certificates))
        try check(linked.certificates?.first(where: { $0.id == cert.id })?.linkedSites.contains(host) == true, "SSL binding")
        let services = try await session.manage(.init(action: .services))
        try check(services.services?.contains { $0.name == "nginx" && $0.state == "active" } == true, "services")
        _ = try await session.manage(.init(action: .control, name: "nginx", verb: "reload"))
        print("PASS Nginx site, PHP-FPM, SSL binding, services and reload")

        let database = "smoke_db"
        _ = try await session.manage(.init(action: .createDatabase, name: database))
        let databases = try await session.manage(.init(action: .databases))
        try check(databases.databases?.contains { $0.name == database } == true, "database")
        _ = try await session.manage(.init(action: .grant, name: database, user: "smoke_user",
                                            password: UUID().uuidString + "a1!"))
        let details = try await session.manage(.init(action: .tables, name: database))
        try check(details.detail?.contains("smoke_user") == true, "database grant")
        for (kind, source) in [("database", "smoke_seed"), ("site", host)] {
            _ = try await session.manage(.init(action: .backup, name: source, kind: kind))
            let response = try await session.manage(.init(action: .backups))
            guard let copy = response.backups?.first(where: { $0.kind == kind && $0.source == source }),
                  copy.size > 0 else { throw Failure(phase: kind + " backup") }
            _ = try await session.manage(.init(action: .verify, name: copy.name))
            _ = try await session.manage(.init(action: .restore, name: copy.name, target: "smoke_copy"))
        }
        let again = try await session.loadOverview()
        try check(again.os == overview.os && session.isActive && sftp.isActive, "shared session")
        print("PASS MySQL, both backups, SHA-256 and restores; all sections shared one SSH session")
    }
}
