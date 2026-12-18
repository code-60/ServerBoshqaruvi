import CryptoKit
import Foundation

struct HostingError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct HostingRequest: Encodable, Identifiable, Sendable {
    enum Action: String, Encodable {
        case services, control, journal, sites, createSite, editSite
        case databases, postgresDatabases, tables, createDatabase, grant
        case certificates, issue, attach, detach, renew
        case backups, backup, verify, restore
    }

    let action: Action
    var name = ""
    var mode = "" {
        didSet { if !mode.isEmpty { spa = false } }
    }
    var active = true
    var www = false
    var spa = false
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
    var domain: String { name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    var wwwDomain: String { "www." + domain }
    var allowsWWW: Bool { !domain.hasPrefix("www.") && wwwDomain.utf8.count <= 253 }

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
        case .postgresDatabases: "PostgreSQL"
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
        let spa: Bool?
        let cms: String?
        let expires: TimeInterval?
        let issueWarning, renewalWarning: String?
        var id: String { [engine, name, path, String(managed)].joined(separator: "\n") }
        var names: [String] { [name] + aliases }
        var hasWWW: Bool { aliases.contains("www." + name) }
        var usesSPA: Bool { managed && mode.isEmpty && spa == true }
        var canCheckCMS: Bool { managed && active && !mode.isEmpty && (cms ?? "").isEmpty }
        var editRequest: HostingRequest {
            HostingRequest(action: .editSite, name: name, mode: mode, active: active, www: hasWWW, spa: usesSPA)
        }

        func tlsRequest(_ action: HostingRequest.Action, selected: Certificate? = nil) -> HostingRequest {
            HostingRequest(action: action, name: name, www: hasWWW, spa: usesSPA,
                           certificate: action == .attach ? selected?.name ?? "" : "",
                           previous: certificate, certificateID: selected?.id ?? "")
        }

        var phpLabel: String {
            if !mode.isEmpty { return "PHP " + mode }
            if usesSPA { return "Статика · SPA" }
            return managed ? "Статика" : "PHP не определён"
        }
        var sslLabel: String {
            if let expires { return "SSL · " + Certificate.validity(expires) }
            if tls { return "SSL · срок неизвестен" }
            return managed ? "HTTP" : "SSL не обнаружен"
        }
    }
    struct DatabaseTable: Decodable, Identifiable {
        let name: String
        let view: Bool
        let size: Int64
        var id: Data { Data(name.utf8) }
    }
    struct DatabaseAccount: Decodable, Identifiable {
        let name: String
        let privileges: [String]
        let grantable: Bool
        var id: Data { Data(name.utf8) }
    }
    let tables: [DatabaseTable]?
    let accounts: [DatabaseAccount]?
    let moreTables, moreGrants: Bool?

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

        func missingNames(for site: Site) -> [String] {
            site.names.filter { !covers($0) }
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
        let metadata: Bool?
        let digest: String?
        var id: String { name }
        var hasMetadata: Bool { kind == "site" && metadata == true }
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
    let certbotSchedule: String?

    var sslSites: [Site] {
        guard readOnly == false else { return [] }
        return (sites ?? []).filter(\.managed)
    }

    var needsCMSLookup: Bool {
        readOnly == false && skipped == 0 && warning?.isEmpty != false
            && sites?.contains(where: \.canCheckCMS) == true
    }

    func renewalCertificate(for site: Site) -> Certificate? {
        guard certbot == true, skipped == 0, sslSites.contains(site),
              site.renewalWarning == "", site.certificate.isEmpty || site.certificate == site.name else { return nil }
        return certificates?.first {
            $0.name == site.name && $0.selectable == true && $0.renewable == true
                && Set($0.domains) == Set(site.names) && $0.linkedSites.allSatisfy { $0 == site.name }
        }
    }

    func canIssue(for site: Site) -> Bool {
        guard certbot == true, skipped == 0, sslSites.contains(site), !site.tls,
              site.certificate.isEmpty, site.issueWarning == "" else { return false }
        return choices(for: site.name).isEmpty
    }

    func choices(for name: String) -> [Certificate] {
        guard let site = sslSites.first(where: { $0.name == name }) else { return [] }
        let now = Date.now.timeIntervalSince1970
        return (certificates ?? []).filter {
            $0.selectable == true && $0.missingNames(for: site).isEmpty
                && $0.starts <= now && $0.expires > now
        }
    }

    func siteConflict(_ request: HostingRequest) -> String? {
        guard !request.domain.isEmpty else { return nil }
        if request.www && !request.allowsWWW {
            return "Укажите основной домен без www. Длина имени вместе с www. ограничена 253 символами."
        }
        let proposed = (request.action == .createSite ? [request.domain] : [])
            + (request.www ? [request.wwwDomain] : [])
        for site in sites ?? [] {
            if request.action == .editSite && site.managed && site.name == request.domain { continue }
            if let conflict = proposed.first(where: { name in
                site.names.contains { Certificate.matches($0, name) }
            }) {
                return "Имя \(conflict) уже использует сайт \(site.name)."
            }
        }
        return nil
    }

    func wwwCertificateProblem(for site: Site) -> String? {
        guard site.tls, !site.certificate.isEmpty,
              let fresh = sslSites.first(where: { $0.name == site.name && $0.tls }),
              fresh.certificate == site.certificate, fresh.aliases == site.aliases,
              let active = certificates?.first(where: {
                  $0.name == site.certificate && $0.linkedSites.contains(site.name)
              }) else {
            return "Не удалось подтвердить привязку SSL. Обновите списки сайтов и сертификатов."
        }
        let now = Date.now.timeIntervalSince1970
        guard active.starts <= now && active.expires > now else {
            return "Проверьте срок действия сертификата в разделе SSL перед добавлением www."
        }
        let missing = (site.names + ["www." + site.name]).filter { !active.covers($0) }
        guard missing.isEmpty else {
            return "Сертификат не покрывает \(missing.joined(separator: ", ")). Сначала подключите сертификат на оба имени в разделе SSL."
        }
        return nil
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

struct OperationsResponse: Decodable, Sendable {
    struct Item: Decodable, Sendable {
        let title, subtitle: String
    }

    struct Action: Identifiable, Decodable, Sendable {
        let id, title, hint: String
        let fields: [Field]
    }

    struct Field: Decodable, Sendable {
        let key, title: String
        let kind, value: String?
        let options: [String]?
        let optional: Bool?

        var initial: String { value ?? (optional == true ? "" : options?.first ?? "") }
    }

    let items: [Item]?
    let actions: [Action]?
    let message, warning, error: String?

    func cmsInstallation(for site: HostingResponse.Site) -> Action? {
        guard site.canCheckCMS, warning?.isEmpty != false, error == nil,
              let action = actions?.first(where: { $0.id == "cms" }),
              let target = action.fields.firstIndex(where: { $0.key == "name" }),
              action.fields[target].kind == "choice",
              action.fields[target].options?.contains(site.name) == true else { return nil }

        // The general installer defaults to the first eligible site. A card has exactly one target.
        var fields = action.fields
        fields[target] = Field(key: "name", title: fields[target].title, kind: "fixed",
                               value: site.name, options: nil, optional: false)
        return Action(id: action.id, title: action.title, hint: action.hint, fields: fields)
    }
}
