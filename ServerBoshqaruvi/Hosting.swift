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
    struct Site: Decodable, Identifiable {
        let name, engine, path, mode, certificate: String
        let active, managed: Bool
        var id: String { [engine, name, path, String(managed)].joined(separator: "\n") }
    }
    struct Database: Decodable, Identifiable {
        let name: String
        let size, count: Int64
        var id: String { name }
    }
    struct Service: Decodable, Identifiable {
        let name, state: String
        var id: String { name }
    }
    struct Certificate: Decodable, Identifiable {
        let name: String
        let expires: TimeInterval
        let domains: [String]
        var id: String { name }
        var validity: String {
            let date = Date(timeIntervalSince1970: expires)
            let label = date.formatted(.dateTime.day().month(.wide).year().locale(Locale(identifier: "ru_RU")))
            return (date > Date() ? "До " : "Истёк ") + label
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
    let journal, certbot: Bool?
}
