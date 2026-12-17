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
        .windowToolbarStyle(.unified)
    }
}

struct DashboardColors {
    private let dark: Bool

    init(_ scheme: ColorScheme) { dark = scheme == .dark }

    var background: Color { color(0x101317, 0xEDF1F6) }
    var panel: Color { color(0x171C21, 0xFAFCFE) }
    var raised: Color { color(0x252D34, 0xE6EDF5) }
    var border: Color { color(0x35414B, 0xC7D3E0) }
    var text: Color { color(0xEFF5F5, 0x19283B) }
    var secondary: Color { color(0xB1BEC6, 0x4C6078) }
    var selection: Color { color(0x183737, 0xD8F0ED) }
    var marker: Color { color(0x64E1D0, 0x00675F) }
    var markerInk: Color { color(0x122337, 0xFFFFFF) }
    var success: Color { color(0x97DFAD, 0x23614F) }
    var error: Color { color(0xFFA99E, 0x922C26) }
    var accent: Color { color(0x11625D, 0x145F59) }
    var water: Color { color(0x091116, 0xE0EAF3) }
    var waterHighlight: Color { color(0x182D35, 0xF1F7FC) }
    var land: Color { color(0x233740, 0xBCD0DF) }
    var landLine: Color { color(0x5D7B85, 0x536D84) }
    var mapSelection: Color { color(0x156760, 0x8ECBC5) }
    var surfaceTop: Color { color(0x20282F, 0xFDFEFF) }
    var surfaceBottom: Color { color(0x191E25, 0xEFF4FA) }
    var selectionTop: Color { color(0x1E4142, 0xEDF5FF) }
    var chartGold: Color { color(0xEAB379, 0x955100) }
    var chartBlue: Color { color(0x8DABFF, 0x345AB1) }
    var primaryButton: Color { color(0x137369, 0x11736A) }

    private func color(_ darkValue: UInt32, _ lightValue: UInt32) -> Color {
        let value = dark ? darkValue : lightValue
        return Color(red: Double(value >> 16) / 255,
                     green: Double((value >> 8) & 255) / 255,
                     blue: Double(value & 255) / 255)
    }
}

struct DashboardPlate: View {
    let colors: DashboardColors
    var emphasized = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        let top = emphasized ? colors.selectionTop : colors.surfaceTop
        let bottom = emphasized ? colors.selection : colors.surfaceBottom
        let edge = emphasized ? colors.marker : colors.landLine
        shape.fill(LinearGradient(colors: [top, bottom], startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                shape.strokeBorder(LinearGradient(
                    colors: [edge.opacity(contrast == .increased ? 1 : (emphasized ? 0.64 : 0.26)), colors.border],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ))
            }
            .allowsHitTesting(false)
    }
}

struct RackMark: View {
    let color: Color

    var body: some View {
        Canvas { context, size in
            let origin = CGPoint(x: size.width * 0.12, y: size.height * 0.18)
            let rackWidth = size.width * 0.76
            let tierHeight = size.height * 0.28
            for row in 0..<2 {
                let y = origin.y + Double(row) * size.height * 0.36
                let frame = CGRect(x: origin.x, y: y, width: rackWidth, height: tierHeight)
                let tier = Path(roundedRect: frame, cornerRadius: tierHeight * 0.24)
                context.stroke(tier, with: .color(color), lineWidth: max(1, size.width * 0.048))
                let light = CGRect(x: frame.maxX - size.width * 0.22, y: y + tierHeight * 0.33,
                                   width: size.width * 0.09, height: tierHeight * 0.34)
                context.fill(Path(roundedRect: light, cornerRadius: light.height / 2), with: .color(color))
                var slot = Path()
                slot.move(to: CGPoint(x: frame.minX + size.width * 0.13, y: frame.midY))
                slot.addLine(to: CGPoint(x: frame.minX + size.width * 0.29, y: frame.midY))
                context.stroke(slot, with: .color(color.opacity(0.7)), lineWidth: max(1, size.width * 0.035))
            }
        }
        .accessibilityHidden(true)
    }
}

struct DashboardActionStyle: ButtonStyle {
    let colors: DashboardColors
    var prominent = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7)
        configuration.label
            .font(.caption.weight(.semibold))
            .foregroundStyle(prominent ? Color.white : colors.text)
            .padding(.horizontal, 11)
            .frame(minHeight: 30)
            .background(LinearGradient(
                colors: prominent ? [colors.primaryButton, colors.accent] : [colors.raised, colors.panel],
                startPoint: .top, endPoint: .bottom
            ), in: shape)
            .overlay(shape.strokeBorder(focused || contrast == .increased ? colors.marker : colors.border))
            .overlay(shape.fill(colors.text.opacity(configuration.isPressed ? 0.12 : 0)))
            .opacity(enabled ? 1 : 0.5)
    }
}
