import SwiftUI

struct WorldGeography {
    private struct DataFile: Decodable {
        let countries: [String: [Double]]
        let rings: [[Double]]
    }

    let countries: [String: GeographicPoint]
    let outlines: Path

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
        let outlines = Path { path in
            for ring in file.rings where ring.count >= 6 && ring.count.isMultiple(of: 2) {
                path.move(to: CGPoint(x: ring[0], y: -ring[1]))
                for index in stride(from: 2, to: ring.count, by: 2) {
                    path.addLine(to: CGPoint(x: ring[index], y: -ring[index + 1]))
                }
                path.closeSubpath()
            }
        }
        guard !countries.isEmpty, !outlines.isEmpty else { return nil }
        return Self(countries: countries, outlines: outlines)
    }()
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
    @State private var center = GeographicPoint(latitude: 0, longitude: 0)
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
        let points = pins.map(\.point)

        return GeometryReader { proxy in
            let size = proxy.size
            let base = baseScale(size)
            let scale = base * min(max(zoom * magnification, 1), 20)
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                              tx: size.width / 2 - center.longitude * scale + pan.width,
                                              ty: size.height / 2 + center.latitude * scale + pan.height)
            let markers = markers(for: pins, in: size, transform: transform)
            ZStack {
                mapSurface(geography, transform: transform)
                .contentShape(Rectangle())
                .gesture(drag(scale: scale))
                .simultaneousGesture(pinch)
                .accessibilityHidden(true)

                ForEach(markers) { marker in
                    mapMarker(marker)
                        .position(marker.position)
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
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { center = pin.point }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Карта серверов")
    }

    private func mapSurface(_ geography: WorldGeography, transform: CGAffineTransform) -> some View {
        Canvas { context, size in
            let land = geography.outlines.applying(transform)
            let grid = Self.graticule.applying(transform)
            let outlineOpacity = contrast == .increased ? 0.78 : 0.57
            context.stroke(grid, with: .color(palette.landLine.opacity(0.23)),
                           style: StrokeStyle(lineWidth: 0.7, dash: [2, 4]))
            context.fill(land, with: .color(palette.land), style: FillStyle(eoFill: true))
            if contrast != .increased {
                var texture = context
                texture.clip(to: land, style: FillStyle(eoFill: true))
                let dots = Path { path in
                    for y in stride(from: 3.0, to: Double(size.height), by: 7) {
                        for x in stride(from: 3.0, to: Double(size.width), by: 7) {
                            path.addEllipse(in: CGRect(x: x, y: y, width: 1.15, height: 1.15))
                        }
                    }
                }
                texture.fill(dots, with: .color(palette.landLine.opacity(0.38)))
                texture.stroke(grid, with: .color(palette.landLine.opacity(0.15)), lineWidth: 0.65)
            }
            context.stroke(land, with: .color(palette.landLine.opacity(outlineOpacity)), lineWidth: 0.7)
        }
    }

    private static let graticule = Path { path in
        for longitude in stride(from: -180, through: 180, by: 15) {
            path.move(to: CGPoint(x: longitude, y: -90))
            path.addLine(to: CGPoint(x: longitude, y: 90))
        }
        for latitude in stride(from: -75, through: 75, by: 15) {
            path.move(to: CGPoint(x: -180, y: -latitude))
            path.addLine(to: CGPoint(x: 180, y: -latitude))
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
            .background(palette.panel, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(palette.marker.opacity(0.8)))
            .position(x: x, y: y)
        }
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
                MapMarkerShape().stroke(palette.marker.opacity(0.5), lineWidth: 1)
                    .frame(width: 31, height: 30)
            }
            MapMarkerShape()
                .fill(selected ? palette.marker : palette.panel)
                .overlay(MapMarkerShape().stroke(palette.marker, lineWidth: 1.1))
                .frame(width: count == 1 ? 19 : 26, height: count == 1 ? 19 : 24)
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
        CGPoint(x: point.longitude, y: -point.latitude).applying(transform)
    }

    private func baseScale(_ size: CGSize) -> Double {
        max(0.01, min((size.width - 32) / 360, (size.height - 38) / 180))
    }

    private func fit(_ points: [GeographicPoint], in size: CGSize) {
        guard let first = points.first else {
            center = GeographicPoint(latitude: 0, longitude: 0)
            zoom = 1
            return
        }
        let lat = points.map(\.latitude)
        let lon = points.map(\.longitude)
        let south = lat.min() ?? first.latitude
        let north = lat.max() ?? first.latitude
        let west = lon.min() ?? first.longitude
        let east = lon.max() ?? first.longitude
        center = GeographicPoint(latitude: (north + south) / 2, longitude: (east + west) / 2)
        let scale = min((size.width - 80) / max(30, east - west), (size.height - 80) / max(28, north - south))
        zoom = min(6, max(1, scale / baseScale(size)))
    }

    private func drag(scale: Double) -> some Gesture {
        DragGesture()
            .updating($pan) { value, state, _ in state = value.translation }
            .onEnded { value in
                center = GeographicPoint(latitude: min(90, max(-90, center.latitude + value.translation.height / scale)),
                                         longitude: min(180, max(-180, center.longitude - value.translation.width / scale)))
            }
    }

    private var pinch: some Gesture {
        MagnifyGesture()
            .updating($magnification) { value, state, _ in state = value.magnification }
            .onEnded { value in zoom = min(20, max(1, zoom * value.magnification)) }
    }
}

private struct MapMarkerShape: Shape {
    func path(in rect: CGRect) -> Path {
        let inset = rect.width * 0.23
        return Path { path in
            path.move(to: CGPoint(x: rect.minX + inset, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX - inset, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX - inset, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX + inset, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
            path.closeSubpath()
        }
    }
}
