import Foundation

@main
enum SiteCMSTests {
    static func main() throws {
        let first = "a.example.test", selected = "z.example.test"
        let fields: [[String: Any]] = [
            ["key": "name", "kind": "choice", "title": "Сайт Nginx",
             "value": first, "options": [first, selected]],
            ["key": "cms", "kind": "choice", "title": "Система", "options": ["WordPress", "Drupal"]],
            ["key": "password", "kind": "secret", "title": "Пароль"]
        ]
        let action: [String: Any] = ["id": "cms", "title": "Установить CMS", "hint": "", "fields": fields]
        let stack = try JSONDecoder().decode(OperationsResponse.self, from:
            JSONSerialization.data(withJSONObject: ["actions": [action]]))
        let base: [String: Any] = ["name": selected, "engine": "Nginx", "path": "/var/www/demo",
                                   "mode": "8.3", "active": true, "managed": true,
                                   "tls": false, "certificate": "", "aliases": []]
        func inventory(site: [String: Any] = [:], readOnly: Bool = false,
                       skipped: Int = 0, warning: String = "") throws -> HostingResponse {
            let data: [String: Any] = ["sites": [base.merging(site) { _, new in new }], "readOnly": readOnly,
                                       "skipped": skipped, "warning": warning]
            return try JSONDecoder().decode(HostingResponse.self, from: JSONSerialization.data(withJSONObject: data))
        }

        let sites = try inventory()
        precondition(sites.needsCMSLookup)
        let site = sites.sites![0]
        let form = stack.cmsInstallation(for: site)!
        precondition(form.id == "cms" && form.fields[0].kind == "fixed")
        precondition(form.fields[0].initial == selected && form.fields[0].options == nil)
        precondition(form.fields[1].initial == "WordPress" && form.fields[1].options?.count == 2)
        precondition(form.fields[2].kind == "secret" && form.fields[2].initial.isEmpty)
        precondition(stack.actions![0].fields[0].initial == first)
        precondition(stack.actions![0].fields[0].options == [first, selected])
        let other = try inventory(site: ["name": first]).sites![0]
        precondition(stack.cmsInstallation(for: other)?.fields[0].initial == first)
        let missing = try inventory(site: ["name": "gone.example.test"]).sites![0]
        precondition(stack.cmsInstallation(for: missing) == nil)
        for changes: [String: Any] in [["managed": false], ["active": false], ["mode": ""], ["cms": "WordPress"]] {
            let unavailable = try inventory(site: changes)
            precondition(!unavailable.needsCMSLookup)
            precondition(stack.cmsInstallation(for: unavailable.sites![0]) == nil)
        }
        for blocked in try [inventory(readOnly: true), inventory(skipped: 1), inventory(warning: "Недоступно")] {
            precondition(!blocked.needsCMSLookup)
        }
        print("PASS site CMS targeting, general picker, unavailable targets and read-only inventory")
    }
}
