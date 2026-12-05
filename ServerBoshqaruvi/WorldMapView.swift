import ImageIO
import SwiftUI

struct WorldGeography {
    private struct DataFile: Decodable {
        let countries: [String: [Double]]
        let rings: [[Double]]
        let regions: [String: [Int]]
    }

    let countries: [String: GeographicPoint]
    let outlines: Path
    let regions: [String: Path]

    static let bundled: Self? = {
        guard let url = Bundle.main.url(forResource: "WorldGeography", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(DataFile.self, from: data)
        else { return nil }

        let countries = file.countries.compactMapValues { values -> GeographicPoint? in
            guard values.count == 2 else { return nil }
            let point = GeographicPoint(latitude: values[1], longitude: values[0])
            return point.isValid ? point : nil
        }
        let rings = file.rings.map { ring in
            Path { path in
                guard ring.count >= 6, ring.count.isMultiple(of: 2) else { return }
                path.move(to: project(latitude: ring[1], longitude: ring[0]))
                for index in stride(from: 2, to: ring.count, by: 2) {
                    path.addLine(to: project(latitude: ring[index + 1], longitude: ring[index]))
                }
                path.closeSubpath()
            }
        }
        let outlines = Path { path in
            for ring in rings { path.addPath(ring) }
        }
        let regions = file.regions.mapValues { indices in
            Path { path in
                for index in indices where rings.indices.contains(index) { path.addPath(rings[index]) }
            }
        }
        guard !countries.isEmpty, !outlines.isEmpty else { return nil }
        return Self(countries: countries, outlines: outlines, regions: regions)
    }()

    static func project(latitude: Double, longitude: Double) -> CGPoint {
        // Bound the Mercator projection at the poles so the camera stays finite.
        let radians = min(85, max(-85, latitude)) * .pi / 180
        return CGPoint(x: longitude, y: -log(tan(.pi / 4 + radians / 2)) * 180 / .pi)
    }
}

struct WorldMapView: View {
    private struct Pin: Identifiable {
        let server: Server
        let point: GeographicPoint
        var id: Server.ID { server.id }
    }

    private struct Marker: Identifiable {
        var pins: [Pin]
        let position: CGPoint
        var id: Server.ID { pins[0].id }
    }

    let servers: [Server]
    let selection: Server.ID?
    let select: (Server.ID) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var center = CGPoint.zero
    @State private var zoom = 1.0
    @GestureState private var pan = CGSize.zero
    @GestureState private var magnification = 1.0

    private var palette: DashboardColors { DashboardColors(scheme) }

    var body: some View {
        Group {
            if let geography = WorldGeography.bundled {
                map(geography)
            } else {
                ContentUnavailableView("Карта недоступна", systemImage: "map")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(palette.water)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(palette.border).allowsHitTesting(false))
    }

    private func map(_ geography: WorldGeography) -> some View {
        let pins = servers.compactMap { server -> Pin? in
            guard let location = server.location,
                  let point = location.point ?? geography.countries[location.countryCode]
            else { return nil }
            return Pin(server: server, point: point)
        }
        let points = pins.map { WorldGeography.project(latitude: $0.point.latitude, longitude: $0.point.longitude) }
        let region = pins.first { $0.id == selection }.flatMap { pin in
            pin.server.location.flatMap { geography.regions[$0.countryCode] }
        }

        return GeometryReader { proxy in
            let size = proxy.size
            let base = baseScale(size)
            let scale = base * min(max(zoom * magnification, 1), 20)
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                              tx: size.width / 2 - center.x * scale + pan.width,
                                              ty: size.height / 2 - center.y * scale + pan.height)
            let markers = markers(for: pins, in: size, transform: transform)
            ZStack {
                mapSurface(geography, region: region, transform: transform)
                    .contentShape(Rectangle())
                    .gesture(drag(scale: scale))
                    .simultaneousGesture(pinch)
                    .accessibilityHidden(true)

                ForEach(markers) { marker in
                    mapMarker(marker)
                        .position(marker.position)
                    if markers.count <= 6, marker.pins.count == 1,
                       let pin = marker.pins.first, pin.id != selection {
                        placeLabel(pin, at: marker.position, in: size)
                    }
                }
                if let marker = markers.first(where: { marker in marker.pins.contains { $0.id == selection } }),
                   let pin = marker.pins.first(where: { $0.id == selection }) {
                    mapCallout(pin, at: marker.position, in: size)
                }
            }
            .clipped()
            .overlay(alignment: .topLeading) {
                if !servers.isEmpty {
                    Label("\(pins.count) из \(servers.count) на карте", systemImage: "map")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(palette.text)
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .background(palette.panel, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(palette.border))
                        .padding(12)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomLeading) {
                Text("Natural Earth")
                    .font(.system(size: 10).monospaced())
                    .foregroundStyle(palette.secondary)
                    .padding(.horizontal, 14).padding(.vertical, 12)
            }
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: 5) {
                    mapButton("Показать все метки", symbol: "scope") { fit(points, in: size) }
                    mapButton("Уменьшить карту", symbol: "minus") { zoom = max(1, zoom / 1.4) }
                        .disabled(zoom <= 1)
                    mapButton("Увеличить карту", symbol: "plus") { zoom = min(20, zoom * 1.4) }
                        .disabled(zoom >= 20)
                }
                .padding(6)
                .background(palette.panel, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border).allowsHitTesting(false))
                .padding(12)
            }
            .onChange(of: points, initial: true) { _, newPoints in fit(newPoints, in: size) }
            .onChange(of: selection) { _, id in
                guard let pin = pins.first(where: { $0.id == id }) else { return }
                let position = project(pin.point, with: transform)
                if !CGRect(origin: .zero, size: size).insetBy(dx: 24, dy: 24).contains(position) {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        center = WorldGeography.project(latitude: pin.point.latitude, longitude: pin.point.longitude)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Карта серверов")
    }

    private func mapSurface(_ geography: WorldGeography, region: Path?, transform: CGAffineTransform) -> some View {
        Canvas { context, size in
            let land = geography.outlines.applying(transform)
            let grid = Self.graticule.applying(transform)
            let highlight = region?.applying(transform)
            let outlineOpacity = contrast == .increased ? 0.85 : 0.55
            let start = CGPoint(x: size.width * 0.2, y: 0)
            let end = CGPoint(x: size.width * 0.78, y: size.height)
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .radialGradient(
                Gradient(colors: [palette.waterHighlight, palette.water]),
                center: CGPoint(x: size.width * 0.4, y: size.height * 0.23),
                startRadius: 0, endRadius: max(size.width, size.height)
            ))
            context.fill(land, with: .linearGradient(
                Gradient(colors: [palette.land, palette.land.opacity(0.74)]), startPoint: start, endPoint: end
            ), style: FillStyle(eoFill: true))
            if let highlight {
                context.fill(highlight, with: .linearGradient(
                    Gradient(colors: [palette.mapSelection, palette.mapSelection.opacity(0.74)]),
                    startPoint: CGPoint(x: highlight.boundingRect.midX, y: highlight.boundingRect.minY),
                    endPoint: CGPoint(x: highlight.boundingRect.midX, y: highlight.boundingRect.maxY)
                ), style: FillStyle(eoFill: true))
            }
            if let relief = Self.relief {
                var shaded = context
                shaded.clip(to: land, style: FillStyle(eoFill: true))
                shaded.blendMode = .softLight
                shaded.opacity = contrast == .increased ? 0.44 : (scheme == .dark ? 0.95 : 0.68)
                shaded.draw(relief, in: CGRect(x: -180, y: -180, width: 360, height: 360).applying(transform))
            }
            context.stroke(grid, with: .color(palette.landLine.opacity(0.23)),
                           style: StrokeStyle(lineWidth: 0.6, dash: [2, 5]))
            context.stroke(land, with: .color(palette.landLine.opacity(outlineOpacity)), lineWidth: 0.65)
            if let highlight {
                context.stroke(highlight, with: .color(palette.marker.opacity(0.18)), lineWidth: 4)
                context.stroke(highlight, with: .color(palette.marker.opacity(0.94)), lineWidth: 1)
            }
        }
    }

    private static let relief: Image? = {
        guard let url = Bundle.main.url(forResource: "WorldRelief", withExtension: "jpg"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        return Image(decorative: image, scale: 1)
    }()

    private static let graticule = Path { path in
        for longitude in stride(from: -180.0, through: 180, by: 15) {
            path.move(to: WorldGeography.project(latitude: 83, longitude: longitude))
            path.addLine(to: WorldGeography.project(latitude: -83, longitude: longitude))
        }
        for latitude in stride(from: -75.0, through: 75, by: 15) {
            path.move(to: WorldGeography.project(latitude: latitude, longitude: -180))
            path.addLine(to: WorldGeography.project(latitude: latitude, longitude: 180))
        }
    }

    private func mapCallout(_ pin: Pin, at point: CGPoint, in size: CGSize) -> some View {
        let width: CGFloat = 164
        let direction: CGFloat = point.x < size.width / 2 ? 1 : -1
        let x = min(max(point.x + direction * (width / 2 + 22), width / 2 + 8), size.width - width / 2 - 8)
        let offset: CGFloat = point.y < size.height - 90 ? 36 : -36
        let y = min(max(point.y + offset, 68), size.height - 52)
        let end = CGPoint(x: x - direction * width / 2, y: y)
        return ZStack {
            Path { path in
                path.move(to: CGPoint(x: point.x + direction * 11, y: point.y - 1))
                path.addLine(to: CGPoint(x: point.x + direction * 14, y: y))
                path.addLine(to: end)
            }
            .stroke(palette.marker, lineWidth: 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(pin.server.name).font(.caption.weight(.semibold)).foregroundStyle(palette.text)
                if let location = pin.server.location {
                    Text(location.label).font(.caption2).foregroundStyle(palette.secondary)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 9).padding(.vertical, 6)
            .frame(width: width, alignment: .leading)
            .background(DashboardPlate(colors: palette, emphasized: true))
            .position(x: x, y: y)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func placeLabel(_ pin: Pin, at point: CGPoint, in size: CGSize) -> some View {
        let name = pin.server.location.map { $0.city ?? $0.countryName } ?? pin.server.name
        let width = min(140, max(62, Double(name.count) * 5.8 + 12))
        let direction: CGFloat = point.x + width + 27 < size.width ? 1 : -1
        let x = min(max(point.x + direction * (width / 2 + 12), width / 2 + 6), size.width - width / 2 - 6)
        return Text(name).font(.caption2.weight(.medium)).lineLimit(1)
            .foregroundStyle(palette.text)
            .frame(width: width, height: 18)
            .background(palette.panel.opacity(0.9), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(palette.border.opacity(0.8)))
            .position(x: x, y: point.y)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func mapMarker(_ marker: Marker) -> some View {
        let pins = marker.pins
        let active = pins.first { $0.id == selection }
        let first = active ?? pins[0]
        let place = first.server.location?.label ?? first.server.name
        return Group {
            if pins.count == 1 {
                Button { select(first.id) } label: {
                    markerLabel(count: 1, selected: active != nil)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(first.server.name + ", " + place)
                .accessibilityAddTraits(active != nil ? .isSelected : [])
                .help(place)
            } else {
                Menu {
                    ForEach(pins) { pin in
                        Button(pin.server.name) { select(pin.id) }
                    }
                } label: {
                    markerLabel(count: pins.count, selected: active != nil)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(place + ", серверов: " + String(pins.count))
            }
        }
    }

    private func markerLabel(count: Int, selected: Bool) -> some View {
        ZStack {
            if selected {
                Circle().fill(palette.marker.opacity(0.16)).frame(width: 27, height: 27)
                Circle().stroke(palette.marker.opacity(0.46), lineWidth: 1)
                    .frame(width: 31, height: 30)
            }
            Circle()
                .fill(selected ? palette.marker : palette.panel)
                .overlay(Circle().stroke(palette.marker, lineWidth: 1.1))
                .frame(width: count == 1 ? 16 : 25, height: count == 1 ? 16 : 25)
            if count == 1 {
                Circle().fill(selected ? palette.markerInk : palette.marker).frame(width: 5, height: 5)
            } else {
                Text(count, format: .number).font(.caption2.bold())
                    .foregroundStyle(selected ? palette.markerInk : palette.marker)
            }
        }
        .frame(width: 32, height: 32)
        .contentShape(Circle())
    }

    private func markers(for pins: [Pin], in size: CGSize, transform: CGAffineTransform) -> [Marker] {
        var result: [Marker] = []
        for pin in pins {
            let point = project(pin.point, with: transform)
            guard CGRect(origin: .zero, size: size).insetBy(dx: 8, dy: 8).contains(point) else { continue }
            if let index = result.firstIndex(where: { hypot($0.position.x - point.x, $0.position.y - point.y) < 30 }) {
                result[index].pins.append(pin)
            } else {
                result.append(Marker(pins: [pin], position: point))
            }
        }
        return result
    }

    private func mapButton(_ label: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(label, systemImage: symbol, action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .frame(width: 25, height: 25)
            .help(label)
    }

    private func project(_ point: GeographicPoint, with transform: CGAffineTransform) -> CGPoint {
        WorldGeography.project(latitude: point.latitude, longitude: point.longitude).applying(transform)
    }

    private func baseScale(_ size: CGSize) -> Double {
        max(0.01, min((size.width - 32) / 360, (size.height - 38) / 250))
    }

    private func fit(_ points: [CGPoint], in size: CGSize) {
        guard let first = points.first else {
            center = .zero
            zoom = 1
            return
        }
        let vertical = points.map(\.y)
        let horizontal = points.map(\.x)
        let top = vertical.min() ?? first.y
        let bottom = vertical.max() ?? first.y
        let west = horizontal.min() ?? first.x
        let east = horizontal.max() ?? first.x
        center = CGPoint(x: (east + west) / 2, y: (top + bottom) / 2)
        let scale = min((size.width - 126) / max(38, east - west), (size.height - 112) / max(36, bottom - top))
        zoom = min(6, max(1, scale / baseScale(size)))
    }

    private func drag(scale: Double) -> some Gesture {
        DragGesture()
            .updating($pan) { value, state, _ in state = value.translation }
            .onEnded { value in
                center = CGPoint(x: min(180, max(-180, center.x - value.translation.width / scale)),
                                 y: min(180, max(-180, center.y - value.translation.height / scale)))
            }
    }

    private var pinch: some Gesture {
        MagnifyGesture()
            .updating($magnification) { value, state, _ in state = value.magnification }
            .onEnded { value in zoom = min(20, max(1, zoom * value.magnification)) }
    }
}
