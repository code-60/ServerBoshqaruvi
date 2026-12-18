// From the project root:
// xcrun swiftc -swift-version 6 ServerBoshqaruvi/Hosting.swift Tests/SiteMigrationTests.swift -o /tmp/SiteMigrationTests
// /tmp/SiteMigrationTests
import Foundation

@main
struct SiteMigrationTests {
    typealias Issue = SiteMigrationReport.Issue
    typealias Object = [String: Any]

    static func main() throws {
        let name = "shop.example.test"
        let alias = "www." + name
        let site: Object = [
            "name": name, "aliases": [alias], "path": "/srv/www/shop",
            "engine": "Nginx + Apache", "mode": "8.3", "managed": false, "active": true,
            "tls": true, "certificate": "", "expires": 200
        ]
        let cert: Object = [
            "id": String(repeating: "a", count: 64), "name": "shop",
            "domains": [name, alias], "linkedSites": [name], "starts": 10, "expires": 200
        ]
        let peer: Object = ["name": "other.example.test", "aliases": [], "path": "/srv/www/other"]
        func changing(_ base: Object, _ fields: Object) -> Object { base.merging(fields) { _, new in new } }
        func decode(_ object: Object) throws -> HostingResponse {
            try JSONDecoder().decode(HostingResponse.self, from: JSONSerialization.data(withJSONObject: object))
        }

        let selected = try decode(["sites": [site]]).sites![0]
        var count = 0
        @discardableResult
        func check(_ expected: Set<Issue>, fresh: Object = [:], ssl: Object = [:],
                   extra: [Object] = [], certificates: [Object]? = nil, skipped: Int = 0,
                   readOnly: Bool = true, timestamp: TimeInterval = 100) throws -> SiteMigrationReport {
            let current = changing(site, fresh)
            let inventory: Object = ["sites": [current] + extra, "skipped": 0, "readOnly": true]
            let bindings: Object = ["sites": [changing(current, ssl)] + extra, "skipped": skipped,
                                    "readOnly": readOnly, "certificates": certificates ?? [cert]]
            let report = try SiteMigrationReport(selected: selected, sites: decode(inventory),
                                                 certificates: decode(bindings), now: Date(timeIntervalSince1970: timestamp))
            count += 1
            precondition(Set(report.issues) == expected, "Case \(count): \(report.issues)")
            return report
        }

        try check([])
        try check([], ssl: ["mode": "", "expires": NSNull()], extra: [changing(site, peer)])
        try check([.incomplete], skipped: 1)
        try check([.ownership], readOnly: false)
        try check([.changed, .ownership], fresh: ["managed": true])
        try check([.changed, .php], fresh: ["mode": ""])
        try check([.changed, .engine], fresh: ["engine": "Nginx"])
        try check([.changed, .path], fresh: ["path": ""])
        try check([.changed], fresh: ["path": "/srv/new"])
        try check([.changed], fresh: ["mode": "8.4"])
        try check([.inconsistent], ssl: ["path": "/srv/new"])
        try check([.inconsistent], ssl: ["mode": "8.5"])
        try check([.inconsistent], ssl: ["aliases": []])
        try check([.ambiguous], ssl: ["name": "gone.example.test", "aliases": [], "path": "/srv/www/gone"])
        try check([.changed, .ambiguous], extra: [changing(site, ["path": "/srv/conflict"])])
        try check([.sharedRoot], extra: [changing(site, ["name": "other.example.test", "aliases": []])])
        try check([.names], extra: [changing(changing(site, peer), ["aliases": [alias]])])
        try check([.names], extra: [changing(changing(site, peer), ["aliases": ["*.example.test"]])])
        try check([.coverage], certificates: [changing(cert, ["domains": [name]])])
        try check([], certificates: [changing(cert, ["domains": [name, "*." + name]])])
        try check([.coverage], certificates: [changing(cert, ["domains": ["*.example.test"]])])
        try check([.shared], certificates: [changing(cert, ["linkedSites": [name, "other.example.test"]])])
        try check([.expiry], certificates: [changing(cert, ["expires": 201])])
        try check([.validity], timestamp: 200)
        try check([.validity], timestamp: 9)
        try check([], timestamp: 10)
        try check([.binding, .expiry], certificates: [])

        let alternate = changing(cert, ["id": String(repeating: "b", count: 64)])
        try check([.binding], certificates: [cert, alternate])
        let unlinked = changing(alternate, ["linkedSites": []])
        try check([.binding, .expiry, .additional], certificates: [unlinked])
        let report = try check([.additional], certificates: [unlinked, cert])
        precondition(report.linked.map(\.id) == [cert["id"] as! String])
        precondition(report.additional.map(\.id) == [unlinked["id"] as! String])

        let fixture = (1...8).map { changing(site, ["name": "site\($0).example.test"]) }
        let sites = try decode(["sites": fixture]).sites!
        let exclusions: Set = [sites[7].name]
        func filtered(_ filter: SiteMigrationFilter) -> [HostingResponse.Site] {
            sites.filter { filter.matches($0, exclusions: exclusions) }
        }
        precondition(filtered(.all) == sites)
        precondition(filtered(.queued) == Array(sites.prefix(7)))
        precondition(filtered(.excluded) == [sites[7]])
        precondition(sites.allSatisfy { SiteMigrationFilter.queued.matches($0, exclusions: []) })
        let managed = try decode(["sites": [changing(site, ["managed": true])]]).sites![0]
        precondition(!SiteMigrationFilter.queued.matches(managed, exclusions: []))
        precondition(!SiteMigrationFilter.excluded.matches(managed, exclusions: [managed.name]))

        let suite = "SiteMigrationTests." + UUID().uuidString
        let local = UserDefaults(suiteName: suite)!
        defer { local.removePersistentDomain(forName: suite) }
        let server = UUID()
        let key = SiteMigrationReport.exclusionKey(serverID: server, endpoint: "demo.test:22", site: name)
        precondition(!key.contains(name) && !key.contains("demo.test"))
        local.set(true, forKey: key)
        let reopened = UserDefaults(suiteName: suite)!
        precondition(reopened.bool(forKey: key))
        precondition(!reopened.bool(forKey: SiteMigrationReport.exclusionKey(serverID: UUID(), endpoint: "demo.test:22", site: name)))
        precondition(!reopened.bool(forKey: SiteMigrationReport.exclusionKey(serverID: server, endpoint: "demo.test:23", site: name)))
        precondition(!reopened.bool(forKey: SiteMigrationReport.exclusionKey(serverID: server, endpoint: "demo.test:22", site: alias)))
        reopened.set(false, forKey: key)
        precondition(!reopened.bool(forKey: key))
        print("Passed \(count) migration comparisons, queue filters (8/7/1), local persistence and isolation.")
        try checkManagedSites()
    }

    static func checkManagedSites() throws {
        let host = "store.example.test"
        let alias = "www." + host
        let now = Date.now.timeIntervalSince1970
        let owned: Object = [
            "name": host, "aliases": [alias], "engine": "Nginx", "path": "/var/www/shop",
            "mode": "", "active": false, "managed": true, "spa": true, "tls": true, "certificate": host
        ]
        func decode(_ fields: Object) throws -> HostingResponse {
            try JSONDecoder().decode(HostingResponse.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        func cert(_ label: String, _ domains: [String], expires: Double? = nil) -> Object {
            ["name": label, "domains": domains, "linkedSites": [host], "id": "id-" + label,
             "starts": now - 5000, "expires": expires ?? (now + 5000), "selectable": true]
        }
        let certs = [cert(host, [host, alias]), cert("partial", [host]), cert("alias", [alias]),
                     cert("wildcard", [host, "*." + host]), cert("wrong", ["*.example.test"]),
                     cert("expired", [host, alias], expires: now - 100)]
        let inventory = try decode(["readOnly": false, "sites": [owned], "certificates": certs])
        let site = inventory.sslSites[0]
        precondition(site.hasWWW && site.usesSPA && site.phpLabel.contains("SPA"))
        precondition(inventory.choices(for: host).map(\.name) == [host, "wildcard"])
        precondition(inventory.choices(for: alias).isEmpty)
        let external = try decode(["readOnly": true, "sites": [owned], "certificates": certs])
        precondition(external.sslSites.isEmpty && external.choices(for: host).isEmpty)
        var detached = owned
        detached["tls"] = false
        detached["certificate"] = ""
        detached["renewalWarning"] = ""
        detached["issueWarning"] = ""
        var expiredLineage = cert(host, [host, alias], expires: now - 30)
        expiredLineage["renewable"] = true
        expiredLineage["linkedSites"] = [String]()
        func capabilities(_ certificates: [Object], skipped: Int = 0, readOnly: Bool = false) throws -> HostingResponse {
            try decode(["readOnly": readOnly, "sites": [detached], "certificates": certificates, "skipped": skipped,
                        "certbot": true, "certbotSchedule": "certbot.timer"])
        }
        let unbound = try capabilities([])
        let http = unbound.sslSites[0]
        precondition(unbound.canIssue(for: http) && unbound.certbotSchedule == "certbot.timer")
        let eligible = try capabilities([certs[0]])
        precondition(!eligible.canIssue(for: http))
        detached["issueWarning"] = "Есть выпуск"
        let renewable = try capabilities([expiredLineage])
        let withLineage = renewable.sslSites[0]
        precondition(!renewable.canIssue(for: withLineage) && renewable.choices(for: host).isEmpty)
        let target = renewable.renewalCertificate(for: withLineage)!
        let renew = withLineage.tlsRequest(.renew, selected: target)
        precondition(renew.previous.isEmpty && renew.www && renew.certificateID == target.id)
        let protected = try capabilities([expiredLineage], readOnly: true)
        precondition(!protected.canIssue(for: http) && protected.renewalCertificate(for: withLineage) == nil)
        let incomplete = try capabilities([expiredLineage], skipped: 1)
        precondition(incomplete.renewalCertificate(for: withLineage) == nil)
        expiredLineage["linkedSites"] = [host, "other.example.test"]
        let shared = try capabilities([expiredLineage])
        precondition(shared.renewalCertificate(for: withLineage) == nil)
        expiredLineage["linkedSites"] = [String]()
        expiredLineage["domains"] = [host, alias, "other.example.test"]
        let extras = try capabilities([expiredLineage])
        precondition(extras.renewalCertificate(for: withLineage) == nil)
        print("Passed TLS renewal eligibility, detached certificate, shared and external site protection.")
        let create = HostingRequest(action: .createSite, name: host)
        precondition(!create.www && !create.spa)
        let configured = site.editRequest
        precondition(configured.www && configured.spa && !configured.active)
        precondition(inventory.siteConflict(configured) == nil && inventory.siteConflict(create) != nil)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(configured)) as! Object
        precondition(encoded["www"] as? Bool == true && encoded["spa"] as? Bool == true)
        var php = configured
        php.mode = "8.3"
        precondition(!php.spa && php.www)
        php.mode = ""
        precondition(!php.spa)
        let active = inventory.choices(for: host)[0]
        for action in [HostingRequest.Action.attach, .issue, .renew, .detach] {
            let request = site.tlsRequest(action, selected: action == .attach || action == .renew ? active : nil)
            precondition(request.www && request.spa && request.previous == host)
            if action == .attach { precondition(request.certificate == host && request.certificateID == active.id) }
        }
        var old = owned
        old["aliases"] = []
        old.removeValue(forKey: "spa")
        let single = try decode(["readOnly": false, "sites": [old], "certificates": certs])
        let legacy = single.sslSites[0]
        precondition(!legacy.editRequest.www && !legacy.editRequest.spa)
        precondition(single.wwwCertificateProblem(for: legacy) == nil)
        let partial = try decode(["readOnly": false, "sites": [old], "certificates": [cert(host, [host])]])
        precondition(partial.wwwCertificateProblem(for: legacy)?.contains(alias) == true)
        let expired = try decode(["readOnly": false, "sites": [old], "certificates": [cert(host, [host, alias], expires: now - 5)]])
        precondition(expired.wwwCertificateProblem(for: legacy) != nil)
        precondition(inventory.wwwCertificateProblem(for: legacy) != nil)
        var collision = old
        collision["name"] = alias
        let overlap = try decode(["readOnly": false, "sites": [old, collision]])
        precondition(overlap.siteConflict(configured) != nil)
        var removed = configured
        removed.www = false
        precondition(overlap.siteConflict(removed) == nil)
        precondition(!HostingRequest(action: .createSite, name: " WWW.example.test ", www: true).allowsWWW)
        let prefix = String(repeating: String(repeating: "a", count: 60) + ".", count: 4)
        precondition(HostingRequest(action: .createSite, name: prefix + "abcde", www: true).allowsWWW)
        precondition(!HostingRequest(action: .createSite, name: prefix + "abcdef", www: true).allowsWWW)
        let backup: Object = ["name": "backup", "path": "/tmp/demo", "kind": "site", "source": host, "size": 84]
        let current = backup.merging(["metadata": true]) { _, new in new }
        let legacyBackup = backup.merging(["metadata": false]) { _, new in new }
        let backups = try decode(["backups": [current, legacyBackup, backup]])
        precondition(backups.backups?.map(\.hasMetadata) == [true, false, false])
        print("Passed site settings, www and SPA persistence, TLS name coverage, backup version checks.")
    }
}
