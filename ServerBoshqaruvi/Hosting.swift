import Foundation

struct HostingError: LocalizedError {
    let message: String
    let unconfirmed: Bool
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
    var isp = false
    var owner = ""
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
        case .editSite: isp ? (active ? "Включить сайт" : "Приостановить сайт") : "Настройки сайта"
        case .tables: "Таблицы и доступ"
        case .createDatabase: "Создать базу"
        case .grant: "Добавить пользователя"
        case .issue: "Выпустить сертификат"
        case .attach: "Подключить сертификат"
        case .detach: "Отключить HTTPS"
        case .renew: isp ? "Запросить продление" : "Проверить продление"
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
    struct Site: Decodable, Identifiable {
        let name, engine, path, mode, certificate: String
        let active, managed, tls: Bool
        let aliases: [String]
        let expires: TimeInterval?
        let owner: String?
        let stateKnown: Bool?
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
        let owner: String?
        var period: String { Self.dateLabel(starts) + " — " + Self.dateLabel(expires) }

        func covers(_ host: String) -> Bool {
            domains.contains { name in
                name == host || (name.hasPrefix("*.") && host.contains(".")
                    && name.dropFirst(2) == host.drop(while: { $0 != "." }).dropFirst())
            }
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
    let owners: [String]?
    let isp, certbot, unconfirmed: Bool?

    var sslSites: [Site] {
        guard readOnly == false else { return [] }
        return (sites ?? []).filter { isp == true ? $0.owner != nil : $0.managed }
    }

    func choices(for name: String, owner: String) -> [Certificate] {
        let now = Date.now.timeIntervalSince1970
        return (certificates ?? []).filter {
            $0.selectable == true && ($0.owner ?? "") == owner && $0.covers(name)
                && $0.starts <= now && $0.expires > now
        }
    }
}
