import SwiftUI

@main
struct ServerBoshqaruviApp: App {
    @State private var catalog = ServerCatalog()

    var body: some Scene {
        Window("Серверы", id: "catalog") {
            CatalogView(catalog: catalog)
                .frame(minWidth: 680, minHeight: 420)
        }
        .defaultSize(width: 880, height: 560)
    }
}
