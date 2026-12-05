import Foundation

struct ServerOverview: Sendable {
    struct Disk: Identifiable, Sendable {
        var id: String { mount }
        let mount: String
        let total: Int64
        let used: Int64
    }

    enum Service: String, CaseIterable, Identifiable, Sendable {
        case nginx = "Nginx"
        case apache = "Apache"
        case mysql = "MySQL"

        var id: Self { self }
    }

    let os: String
    let uptime: Int64
    let load: [Double]
    let memoryTotal: Int64
    let memoryAvailable: Int64
    let disks: [Disk]
    let services: Set<Service>
    let fetchedAt = Date()

    init(output: String) throws {
        var os: String?
        var uptime: Int64?
        var load: [Double] = []
        var memory: (total: Int64, available: Int64)?
        var disks: [Disk] = []
        var services: Set<Service> = []
        let lines = output.split(whereSeparator: \.isNewline)
        guard let start = lines.firstIndex(of: "SB-OVERVIEW-1"),
              let end = lines[(start + 1)...].firstIndex(of: "SB-END") else {
            throw SSHFailure.invalidOverview
        }

        for line in lines[(start + 1)..<end] {
            let fields = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            switch (fields[0], fields.count) {
            case ("os", 2):
                os = String(fields[1])
            case ("uptime", 2):
                uptime = Int64(fields[1])
            case ("load", 4):
                load = fields.dropFirst().compactMap { Double($0) }
            case ("memory", 3):
                if let total = Int64(fields[1]), let available = Int64(fields[2]) {
                    memory = (total, available)
                }
            case ("disk", 4):
                if let total = Int64(fields[1]), let used = Int64(fields[2]),
                   total > 0, (0...total).contains(used),
                   !fields[3].isEmpty, !disks.contains(where: { $0.mount == fields[3] }) {
                    disks.append(Disk(mount: String(fields[3]), total: total, used: used))
                }
            case ("service", 2):
                if let service = Service(rawValue: String(fields[1])) { services.insert(service) }
            default:
                break
            }
        }

        guard let os, !os.isEmpty, let uptime, uptime >= 0,
              load.count == 3, load.allSatisfy({ $0.isFinite && $0 >= 0 }),
              let memory, memory.total > 0, (0...memory.total).contains(memory.available) else {
            throw SSHFailure.invalidOverview
        }
        self.os = os
        self.uptime = uptime
        self.load = load
        memoryTotal = memory.total
        memoryAvailable = memory.available
        self.disks = disks
        self.services = services
    }

    // The command is fixed. No connection settings or user input enter the remote shell.
    static let command = #"""
    set -e
    export LC_ALL=C
    printf 'SB-OVERVIEW-1\n'
    awk '/^PRETTY_NAME=/ { sub(/^PRETTY_NAME="?/, ""); sub(/"$/, ""); print "os\t" $0 }' /etc/os-release
    awk '{ printf "uptime\t%.0f\n", int($1) }' /proc/uptime
    awk '{ printf "load\t%s\t%s\t%s\n", $1, $2, $3 }' /proc/loadavg
    awk '
        /^MemTotal:/ { t = $2 }
        /^MemAvailable:/ { a = $2 }
        END { if (t > 0 && a != "") printf "memory\t%.0f\t%.0f\n", t * 1024, a * 1024 }
    ' /proc/meminfo
    disks=$(df -Pk -l -x tmpfs -x devtmpfs -x squashfs)
    printf '%s\n' "$disks" | awk 'NR > 1 && $2 > 0 {
        printf "disk\t%.0f\t%.0f\t", $2 * 1024, $3 * 1024
        for (i = 0; i < 5; i++) sub(/^[^[:space:]]+[[:space:]]+/, "")
        print
    }'
    processes=$(ps -eo comm=)
    printf '%s\n' "$processes" | awk '
        $1 == "nginx" { nginx = 1 }
        $1 == "apache2" || $1 == "httpd" { apache = 1 }
        $1 == "mysqld" { mysql = 1 }
        END {
            if (nginx) print "service\tNginx"
            if (apache) print "service\tApache"
            if (mysql) print "service\tMySQL"
        }
    '
    printf 'SB-END\n'
    """#
}
