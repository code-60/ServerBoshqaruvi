import CryptoKit
import Foundation

struct HostingError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct HostingRequest: Encodable, Identifiable, Sendable {
    enum Action: String, Encodable {
        case services, control, journal, sites, createSite, editSite
        case databases, tables, createDatabase, grant
        case certificates, issue, attach, detach, renew
        case backups, backup, verify, restore
    }

    let action: Action
    var name = ""
    var mode = ""
    var active = true
    var kind = ""
    var verb = ""
    var certificate = ""
    var email = ""
    var terms = false
    var user = ""
    var password = ""
    var target = ""
    var previous = ""
    var certificateID = ""

    var id: String { action.rawValue + name + verb }

    var timeout: Int64 {
        switch action {
        case .backup, .restore, .verify: 960
        case .renew, .issue: 360
        default: 150
        }
    }

    var title: String {
        switch action {
        case .sites: "Сайты"
        case .databases: "Базы данных"
        case .certificates: "Сертификаты"
        case .services: "Службы"
        case .backups: "Бэкапы"
        case .createSite: "Создать сайт"
        case .editSite: "Настройки сайта"
        case .tables: "Таблицы и доступ"
        case .createDatabase: "Создать базу"
        case .grant: "Добавить пользователя"
        case .issue: "Выпустить сертификат"
        case .attach: "Подключить сертификат"
        case .detach: "Отключить HTTPS"
        case .renew: "Проверить продление"
        case .backup: "Создать копию"
        case .verify: "Проверить SHA-256"
        case .restore: "Восстановить копию"
        case .journal: "Журнал службы"
        case .control:
            switch verb {
            case "start": "Запустить службу"
            case "stop": "Остановить службу"
            case "restart": "Перезапустить службу"
            default: "Перечитать настройки"
            }
        }
    }
}

struct HostingResponse: Decodable, Sendable {
    struct Site: Decodable, Identifiable, Equatable {
        let name, engine, path, mode, certificate: String
        let active, managed, tls: Bool
        let aliases: [String]
        let expires: TimeInterval?
        var id: String { [engine, name, path, String(managed)].joined(separator: "\n") }
        var phpLabel: String {
            if !mode.isEmpty { return "PHP " + mode }
            return managed ? "Статика" : "PHP не определён"
        }
        var sslLabel: String {
            if let expires { return "SSL · " + Certificate.validity(expires) }
            if tls { return "SSL · срок неизвестен" }
            return managed ? "HTTP" : "SSL не обнаружен"
        }
    }
    struct Database: Decodable, Identifiable {
        let name: String
        let size, count: Int64
        let actionable: Bool?
        var id: String { name }
    }
    struct Service: Decodable, Identifiable {
        let name, state: String
        var id: String { name }
    }
    struct Certificate: Decodable, Identifiable {
        let id, name: String
        let starts, expires: TimeInterval
        let domains: [String]
        let selectable, renewable: Bool?
        let linkedSites: [String]
        var period: String { Self.dateLabel(starts) + " — " + Self.dateLabel(expires) }

        func covers(_ host: String) -> Bool {
            domains.contains { Self.matches($0, host) }
        }

        static func matches(_ name: String, _ host: String) -> Bool {
            name == host || (name.hasPrefix("*.") && host.contains(".")
                && name.dropFirst(2) == host.drop(while: { $0 != "." }).dropFirst())
        }

        private static func dateLabel(_ value: TimeInterval) -> String {
            Date(timeIntervalSince1970: value)
                .formatted(.dateTime.day().month(.wide).year().locale(Locale(identifier: "ru_RU")))
        }

        static func validity(_ expires: TimeInterval) -> String {
            (expires > Date().timeIntervalSince1970 ? "До " : "Истёк ") + dateLabel(expires)
        }
    }
    struct Backup: Decodable, Identifiable {
        let name, path, kind, source: String
        let size: Int64
        var id: String { name }
        var time: String {
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.timeZone = TimeZone(secondsFromGMT: 0)
            parser.dateFormat = "yyyyMMdd-HHmmss"
            return parser.date(from: String(name.prefix(15)))?.formatted(date: .abbreviated, time: .shortened) ?? name
        }
    }

    let warning, message, error, detail, folder: String?
    let services: [Service]?
    let sites: [Site]?
    let databases: [Database]?
    let backups: [Backup]?
    let certificates: [Certificate]?
    let modes: [String]?
    let journal, readOnly: Bool?
    let skipped: Int?
    let certbot: Bool?

    var sslSites: [Site] {
        guard readOnly == false else { return [] }
        return (sites ?? []).filter(\.managed)
    }

    func choices(for name: String) -> [Certificate] {
        let now = Date.now.timeIntervalSince1970
        return (certificates ?? []).filter {
            $0.selectable == true && $0.covers(name)
                && $0.starts <= now && $0.expires > now
        }
    }
}

enum SiteMigrationFilter: String, CaseIterable {
    case all = "Все"
    case queued = "В очереди"
    case excluded = "Исключены"

    func matches(_ site: HostingResponse.Site, exclusions: Set<String>) -> Bool {
        switch self {
        case .all: true
        case .queued: !site.managed && !exclusions.contains(site.name)
        case .excluded: !site.managed && exclusions.contains(site.name)
        }
    }
}

/// A comparison of two read-only inventories. It never grants permission to write.
struct SiteMigrationReport {
    typealias Site = HostingResponse.Site
    typealias Certificate = HostingResponse.Certificate

    enum Issue: String {
        case incomplete = "Часть файлов или конфигураций пропущена. Сверьте оба списка полностью."
        case ownership = "Изменился режим управления. Обновите раздел «Сайты»."
        case changed = "Карточка устарела. Закройте сверку и обновите раздел «Сайты»."
        case inconsistent = "Данные виртуального хоста в списках сайтов и SSL расходятся."
        case ambiguous = "Не удалось однозначно определить виртуальный хост в обоих списках."
        case names = "Имена сайта пересекаются с другим виртуальным хостом."
        case path = "Не удалось определить корневой каталог сайта."
        case sharedRoot = "Другой виртуальный хост использует тот же каталог."
        case engine = "Связка Nginx и Apache не подтверждена."
        case php = "Обработчик PHP не определён."
        case binding = "Для пилота нужна подтверждённая привязка одного выпуска SSL."
        case expiry = "Срок по данным сайта неизвестен или не совпадает с привязкой SSL."
        case shared = "Выпуск связан с другими сайтами. Проверьте совместное продление."
        case coverage = "Сертификат не покрывает все имена сайта."
        case validity = "Срок действия привязанного выпуска ещё не начался или уже истёк."
        case additional = "Есть другие выпуски для этих имён. Выясните, где они используются и продлеваются."
    }

    let checkedAt: Date
    let site: Site?
    let linked: [Certificate]
    let additional: [Certificate]
    let issues: [Issue]

    static func exclusionKey(serverID: UUID, endpoint: String, site: String) -> String {
        let identity = [serverID.uuidString, endpoint.lowercased(), site.lowercased()].joined(separator: "\0")
        let digest = SHA256.hash(data: Data(identity.utf8))
        return "SiteMigration.excluded." + Data(digest).base64EncodedString()
    }

    init(selected: Site, sites: HostingResponse, certificates: HostingResponse, now: Date = .now) {
        checkedAt = now
        var problems: [Issue] = []
        if sites.skipped != 0 || certificates.skipped != 0 || certificates.certificates == nil
            || sites.sites == nil || certificates.sites == nil {
            problems.append(.incomplete)
        }
        let hosts = sites.sites ?? []
        let sslHosts = certificates.sites ?? []
        let current = hosts.filter { $0.name == selected.name }
        let fromSSL = sslHosts.filter { $0.name == selected.name }
        let fresh = current.count == 1 ? current.first : nil
        site = fresh
        if sites.readOnly != true || certificates.readOnly != true || selected.managed
            || (current + fromSSL).contains(where: \.managed) {
            problems.append(.ownership)
        }
        if fresh != selected { problems.append(.changed) }
        if let fresh, fromSSL.count == 1, let other = fromSSL.first {
            // The SSL inventory does not resolve PHP pools or calculate the site's minimum expiry.
            if fresh.id != other.id || fresh.aliases != other.aliases || fresh.tls != other.tls
                || (!other.mode.isEmpty && other.mode != fresh.mode) {
                problems.append(.inconsistent)
            }
        } else {
            problems.append(.ambiguous)
        }

        let target = fresh ?? selected
        let names = [target.name] + target.aliases
        let peers = (hosts + sslHosts).filter { $0.name != target.name }
        if peers.contains(where: { peer in
            ([peer.name] + peer.aliases).contains { other in
                names.contains { Certificate.matches($0, other) || Certificate.matches(other, $0) }
            }
        }) {
            problems.append(.names)
        }
        if !target.path.hasPrefix("/") || target.path == "/" {
            problems.append(.path)
        } else if peers.contains(where: { $0.path == target.path }) {
            problems.append(.sharedRoot)
        }
        let engines = target.engine.components(separatedBy: " + ")
        if !engines.contains("Nginx") || !engines.contains("Apache") { problems.append(.engine) }
        if target.mode.isEmpty { problems.append(.php) }

        let all = certificates.certificates ?? []
        linked = all.filter { $0.linkedSites.contains(target.name) }
        additional = all.filter { cert in
            !cert.linkedSites.contains(target.name) && names.contains(where: cert.covers)
        }
        if !target.tls || linked.count != 1 { problems.append(.binding) }
        if target.expires == nil || target.expires != linked.map(\.expires).min() { problems.append(.expiry) }
        if linked.contains(where: { $0.linkedSites.contains(where: { $0 != target.name }) }) {
            problems.append(.shared)
        }
        if linked.contains(where: { cert in !names.allSatisfy(cert.covers) }) { problems.append(.coverage) }
        let timestamp = now.timeIntervalSince1970
        if linked.contains(where: { $0.starts > timestamp || $0.expires <= timestamp }) { problems.append(.validity) }
        if !additional.isEmpty { problems.append(.additional) }
        issues = problems
    }
}
