import SwiftUI

@main
struct ServerBoshqaruviApp: App {
    @State private var catalog = ServerCatalog()

    var body: some Scene {
        Window("Серверы", id: "catalog") {
            CatalogView(catalog: catalog)
                .frame(minWidth: 680, minHeight: 420)
        }
        .defaultSize(width: 1200, height: 760)
    }
}

struct DashboardColors {
    private let dark: Bool

    init(_ scheme: ColorScheme) { dark = scheme == .dark }

    var background: Color { color(0x0B1424, 0xF3F6FA) }
    var panel: Color { color(0x111E33, 0xFFFFFF) }
    var raised: Color { color(0x172740, 0xE9EFF8) }
    var border: Color { color(0x2A3C57, 0xCFD8E6) }
    var text: Color { color(0xF0F5FC, 0x152338) }
    var secondary: Color { color(0xA8B7CE, 0x475973) }
    var selection: Color { color(0x203F76, 0xDCE8FF) }
    var marker: Color { color(0x60CFFF, 0x1254B6) }
    var success: Color { color(0x65E3AE, 0x03654A) }
    var error: Color { color(0xFF9CA8, 0xA82038) }
    var accent: Color { color(0x1756DB, 0x1756DB) }
    var water: Color { color(0x0B1929, 0xE9F1F9) }
    var land: Color { color(0x213B56, 0xCBDCEB) }

    private func color(_ darkValue: UInt32, _ lightValue: UInt32) -> Color {
        let value = dark ? darkValue : lightValue
        return Color(red: Double(value >> 16) / 255,
                     green: Double((value >> 8) & 255) / 255,
                     blue: Double(value & 255) / 255)
    }
}
