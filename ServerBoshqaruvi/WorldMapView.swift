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
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border).allowsHitTesting(false))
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
            ZStack {
                Canvas { context, _ in
                    let map = geography.outlines.applying(transform)
                    context.fill(map, with: .color(palette.land), style: FillStyle(eoFill: true))
                    context.stroke(map, with: .color(palette.marker.opacity(0.24)), lineWidth: 0.6)
                }
                .contentShape(Rectangle())
                .gesture(drag(scale: scale))
                .simultaneousGesture(pinch)
                .accessibilityHidden(true)

                ForEach(markers(for: pins, in: size, transform: transform)) { marker in
                    mapMarker(marker)
                        .position(marker.position)
                }
            }
            .clipped()
            .overlay(alignment: .bottomLeading) {
                Text("Natural Earth")
                    .font(.system(size: 10))
                    .foregroundStyle(palette.secondary)
                    .padding(10)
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
                .padding(10)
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
        .overlay(alignment: .bottom) {
            if active != nil {
                Text(place)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.text)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(palette.panel, in: RoundedRectangle(cornerRadius: 5))
                    .fixedSize()
                    .offset(y: 18)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private func markerLabel(count: Int, selected: Bool) -> some View {
        ZStack {
            Circle().fill(palette.marker.opacity(selected ? 0.35 : 0.18))
                .frame(width: 30, height: 30)
            if count == 1 {
                Image(systemName: "mappin.circle.fill")
                    .font(.system(size: selected ? 24 : 18))
                    .foregroundStyle(palette.marker)
            } else {
                Circle().fill(palette.panel)
                    .overlay(Circle().strokeBorder(palette.marker, lineWidth: 1.5))
                    .frame(width: 24, height: 24)
                Text(count, format: .number).font(.caption2.bold()).foregroundStyle(palette.text)
            }
        }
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
