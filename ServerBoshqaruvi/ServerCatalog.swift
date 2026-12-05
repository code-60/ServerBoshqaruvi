import Foundation
import Network
import Observation

struct GeographicPoint: Codable, Hashable {
    let latitude: Double
    let longitude: Double

    var isValid: Bool { (-90...90).contains(latitude) && (-180...180).contains(longitude) }
}

struct ServerLocation: Codable, Equatable {
    let countryCode: String
    let city: String?
    let point: GeographicPoint?

    var countryName: String {
        Locale(identifier: "ru_RU").localizedString(forRegionCode: countryCode) ?? countryCode
    }

    var label: String { [city, countryName].compactMap { $0 }.joined(separator: ", ") }

    func validated() throws -> Self {
        let code = countryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard code.utf8.count == 2, code.utf8.allSatisfy({ (65...90).contains($0) }) else {
            throw CatalogError.invalidCountry
        }
        guard point?.isValid != false else { throw CatalogError.invalidCoordinates }
        let cleanCity = city?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self(countryCode: code, city: cleanCity?.isEmpty == false ? cleanCity : nil, point: point)
    }
}

struct Server: Codable, Identifiable {
    var id = UUID()
    var name = ""
    var address = ""
    var notes = ""
    var sshPort: Int?
    var location: ServerLocation?

    var port: Int { sshPort ?? 22 }
    var endpoint: String { (address.contains(":") ? "[" + address + "]" : address) + ":" + String(port) }

    func validated() throws -> Server {
        var server = self
        server.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        server.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        server.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !server.name.isEmpty else { throw CatalogError.missingName }
        guard Self.isHost(server.address) else { throw CatalogError.invalidAddress }
        guard (1...65535).contains(server.port) else { throw CatalogError.invalidPort }
        server.location = try location?.validated()
        return server
    }

    private static func isHost(_ address: String) -> Bool {
        if IPv4Address(address) != nil || IPv6Address(address) != nil { return true }
        let host = address.hasSuffix(".") ? address.dropLast() : address[...]
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count > 1 && host.allSatisfy({ $0.isNumber || $0 == "." }) { return false }
        return !labels.isEmpty && labels.allSatisfy { label in
            label.range(of: #"^[\p{L}\p{N}](?:[\p{L}\p{N}-]*[\p{L}\p{N}])?$"#, options: .regularExpression) != nil
        }
    }
}

enum CatalogError: LocalizedError {
    case missingName
    case invalidAddress
    case invalidPort
    case invalidCountry
    case invalidCoordinates
    case unsupportedVersion(Int)
    case duplicateServer

    var errorDescription: String? {
        switch self {
        case .missingName:
            "Введите название сервера."
        case .invalidAddress:
            "Введите имя хоста, IPv4 или IPv6 без URL и порта."
        case .invalidPort:
            "Введите порт SSH от 1 до 65535."
        case .invalidCountry:
            "Выберите страну сервера."
        case .invalidCoordinates:
            "Укажите широту от −90 до 90 и долготу от −180 до 180."
        case .unsupportedVersion(let version):
            "Эта версия приложения не поддерживает формат каталога версии \(version)."
        case .duplicateServer:
            "В файле несколько записей с одинаковым идентификатором."
        }
    }
}

private struct CatalogFile: Codable {
    var version: Int
    var servers: [Server]

    static func decode(_ data: Data) throws -> [Server] {
        let file = try JSONDecoder().decode(Self.self, from: data)
        guard file.version == 1 else { throw CatalogError.unsupportedVersion(file.version) }
        let servers = try file.servers.map { try $0.validated() }
        guard Set(servers.map(\.id)).count == servers.count else { throw CatalogError.duplicateServer }
        return servers
    }

    static func encode(_ servers: [Server]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Self(version: 1, servers: servers))
    }
}

@MainActor
@Observable
final class ServerCatalog {
    private(set) var servers: [Server] = []
    private(set) var loadError: Error?
    private let fileURL: URL

    init(fileURL: URL = URL.applicationSupportDirectory
        .appending(path: "ServerBoshqaruvi/servers.json")) {
        self.fileURL = fileURL
        reload()
    }

    func reload() {
        do {
            servers = try CatalogFile.decode(Data(contentsOf: fileURL))
            loadError = nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            servers = []
            loadError = nil
        } catch {
            loadError = error
        }
    }

    @discardableResult
    func save(_ draft: Server) throws -> Server {
        let server = try draft.validated()
        var updated = servers
        if let index = updated.firstIndex(where: { $0.id == server.id }) {
            updated[index] = server
        } else {
            updated.append(server)
        }
        try write(updated)
        return server
    }

    func remove(_ id: Server.ID) throws {
        try write(servers.filter { $0.id != id })
    }

    func exportData() throws -> Data {
        if let loadError { throw loadError }
        return try CatalogFile.encode(servers)
    }

    func importData(_ data: Data) throws -> (added: Int, skipped: Int) {
        if let loadError { throw loadError }
        let incoming = try CatalogFile.decode(data)
        let existingIDs = Set(servers.map(\.id))
        let additions = incoming.filter { !existingIDs.contains($0.id) }
        if !additions.isEmpty { try write(servers + additions) }
        return (additions.count, incoming.count - additions.count)
    }

    private func write(_ updated: [Server]) throws {
        if let loadError { throw loadError }
        let data = try CatalogFile.encode(updated)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
        servers = updated
    }
}
