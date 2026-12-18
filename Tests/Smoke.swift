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
        for module in ["stack", "data", "network", "security", "limits", "automation"] {
            let result = try await session.operations(module)
            guard result.items != nil, let actions = result.actions else { throw Failure(phase: "Missing inventory " + module) }
            print("SSH " + module + " · \(result.items?.count ?? 0) items · \(actions.count) actions")
        }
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

        let home = "/root/smoke"
        let folderName = "тест файлов"
        let folder = SFTPClient.join(home, folderName)
        let filename = "текст.txt"
        func entry(_ name: String, in path: String) async throws -> RemoteFile {
            guard let item = try await sftp.directory(path).files.first(where: { $0.name == name }) else {
                throw Failure(phase: "SFTP missing fixture")
            }
            return item
        }
        let binary = try await entry("пример.bin", in: home)
        do {
            _ = try await sftp.openText(binary, in: home)
            throw Failure(phase: "accepted binary text")
        } catch SFTPError.invalidText {}
        let link = try await entry("smoke-link", in: "/root")
        try check(link.kind == .other, "link kind")
        do {
            _ = try await sftp.openText(link, in: "/root")
            throw Failure(phase: "opened a link")
        } catch SFTPError.unsupportedFile {}
        do {
            try await sftp.createFolder(in: home, name: "../escape")
            throw Failure(phase: "accepted a path as a name")
        } catch SFTPError.invalidName {}
        try await sftp.createFolder(in: home, name: folderName)
        try await sftp.writeText("строка 1\n", in: folder, name: filename)
        do {
            try await sftp.writeText("", in: folder, name: filename)
            throw Failure(phase: "silently replaced a file")
        } catch SFTPError.alreadyExists {}
        let original = try await sftp.openText(entry(filename, in: folder), in: folder)
        try check(original.text == "строка 1\n", "text read")
        try await sftp.writeText("строка 2\n", in: folder, name: filename, replacing: original)
        let updated = try await sftp.openText(entry(filename, in: folder), in: folder)
        let before = original.file.attributes
        let after = updated.file.attributes
        try check(updated.text == "строка 2\n" && before.owner != nil && before.owner == after.owner &&
                  before.group != nil && before.group == after.group && before.mode != nil && before.mode == after.mode,
                  "UTF-8 replacement and permissions")
        // Model two same-size edits within the same SFTP v3 timestamp even on a slow test host.
        let stale = RemoteText(folder: folder, file: updated.file, text: original.text)
        do {
            try await sftp.writeText("conflict", in: folder, name: filename, replacing: stale)
            throw Failure(phase: "overwrote newer content")
        } catch SFTPError.changedFile {}
        let preserved = try await sftp.openText(entry(filename, in: folder), in: folder)
        try check(preserved.text == updated.text, "discarded newer content")
        do {
            try await sftp.remove(entry(folderName, in: home), in: home)
            throw Failure(phase: "deleted nonempty directory")
        } catch SFTPError.folderNotEmpty {}
        let full = String(repeating: "я", count: SFTPClient.textLimit / 2)
        do {
            try await sftp.writeText(full + "x", in: folder, name: filename, replacing: preserved)
            throw Failure(phase: "accepted oversized text")
        } catch SFTPError.textTooLarge {}
        try await sftp.writeText(full, in: folder, name: filename, replacing: preserved)
        let limit = try await sftp.openText(entry(filename, in: folder), in: folder)
        try check(limit.text == full, "UTF-8 byte limit")
        try await sftp.remove(limit.file, in: folder)
        try check(try await sftp.directory(folder).files.isEmpty, "text temporary files")
        try await sftp.remove(entry(folderName, in: home), in: home)
        try check(try await sftp.directory(home).files.map(\.name) == [binary.name], "folder removal")
        print("PASS SFTP folder, UTF-8 editor, permissions, conflicts, links, size limits and removal")

        let web = "web.example.test"
        let created = try await session.operations("stack", action: "domain",
                                                   values: ["engine": "nginx", "name": web, "www": "Да"])
        try check(created.message != nil, "stack action")
        let list = try await session.manage(.init(action: .sites))
        try check(list.sites?.contains(where: { $0.name == web && $0.managed }) == true, "stack inventory")
        do {
            _ = try await session.operations("security", action: "allowWeb", values: ["port": "22"])
            throw Failure(phase: "unknown firewall action accepted")
        } catch is HostingError {}
        print("PASS native module actions, domain creation and firewall rejection")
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
        try check(details.accounts?.contains { $0.name.contains("smoke_user") && $0.privileges.contains("SELECT") } == true,
                  "database grant")
        let tables = try await session.manage(.init(action: .tables, name: "smoke_seed"))
        try check(tables.tables?.contains { $0.name == "orders" && !$0.view } == true
                  && tables.tables?.contains { $0.name == "summary" && $0.view } == true, "tables and views")
        var sources = [("database", "smoke_seed"), ("site", host)]
        if ProcessInfo.processInfo.environment["SB_SMOKE_POSTGRES"] == "1" {
            let postgres = try await session.manage(.init(action: .postgresDatabases))
            try check(postgres.databases?.contains { $0.name == "smoke_pg" } == true, "PostgreSQL inventory")
            _ = try await session.operations("data", action: "pgCreate", values: ["database": "new_pg"])
            let target = ["job": "PostgreSQL · smoke_pg"]
            _ = try await session.operations("automation", action: "postgres", values: ["name": "smoke_pg", "at": "02:17"])
            _ = try await session.operations("automation", action: "run", values: target)
            _ = try await session.operations("automation", action: "disable", values: target)
            print("PASS PostgreSQL creation, scheduling, run and disable")
            sources.append(("postgres", "smoke_pg"))
        }
        for (kind, source) in sources {
            _ = try await session.manage(.init(action: .backup, name: source, kind: kind))
            let response = try await session.manage(.init(action: .backups))
            guard let copy = response.backups?.first(where: { $0.kind == kind && $0.source == source }),
                  copy.size > 0 else { throw Failure(phase: kind + " backup") }
            _ = try await session.manage(.init(action: .verify, name: copy.name))
            _ = try await session.manage(.init(action: .restore, name: copy.name, target: "smoke_copy"))
            try await checkDownload(copy, sftp, dir)

        }
        let again = try await session.loadOverview()
        try check(again.os == overview.os && session.isActive && sftp.isActive, "shared session")
        print("PASS MySQL, backups, SHA-256 and restores; all sections shared one SSH session")
    }

    static func checkDownload(_ copy: HostingResponse.Backup, _ sftp: SFTPClient, _ work: URL) async throws {
        let dest = work.appending(path: "Export-" + copy.kind)
        let fm = FileManager.default
        try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        let task = Task {
            try await sftp.downloadBackup(copy, into: dest) { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await task.value
            throw Failure(phase: "cancelled export published")
        } catch is CancellationError {}
        try check(try fm.contentsOfDirectory(atPath: dest.path).isEmpty, "cancelled export cleanup")

        let local = try await sftp.downloadBackup(copy, into: dest) { _, _ in }
        let file = copy.kind == "site" ? "site.tar.gz" : (copy.kind == "postgres" ? "database.dump" : "database.sql")
        let payload = local.appending(path: file)
        let contents = try Data(contentsOf: payload)
        try check(contents.count == copy.size, "payload size")
        try check(Set(try fm.contentsOfDirectory(atPath: local.path)) == ["manifest.json", file], "backup pair")
        do {
            _ = try await sftp.downloadBackup(copy, into: dest) { _, _ in }
            throw Failure(phase: "duplicate export")
        } catch let error as HostingError {
            try check(error.message.contains("уже есть"), "export collision")
        }

        var corrupt = contents
        corrupt[0] ^= 1
        let damaged = work.appending(path: "damaged")
        try corrupt.write(to: damaged)
        let remote = copy.path + "/" + file
        let alternate = dest.appending(path: "broken")
        try fm.createDirectory(at: alternate, withIntermediateDirectories: false)
        try await sftp.upload(damaged, to: remote, replacing: true) { _, _ in }
        do {
            _ = try await sftp.downloadBackup(copy, into: alternate) { _, _ in }
            throw Failure(phase: "bad checksum accepted")
        } catch let error as HostingError {
            try check(error.message.contains("SHA-256"), "damaged export")
        }
        try check(try fm.contentsOfDirectory(atPath: alternate.path).isEmpty, "damaged export cleanup")
        try await sftp.upload(payload, to: remote, replacing: true) { _, _ in }
        try check(try Data(contentsOf: payload) == contents, "preserved export")
        print("PASS \(copy.kind) export pair, cancellation, collision and checksum rejection")
    }
}
