import SwiftUI

struct ServerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State private var draft: Server
    @State private var port: String
    @State private var country: String
    @State private var city: String
    @State private var latitude: String
    @State private var longitude: String
    @State private var errorMessage: String?
    private let isNew: Bool
    private let save: (Server) throws -> Void

    init(server: Server?, save: @escaping (Server) throws -> Void) {
        let point = server?.location?.point
        _draft = State(initialValue: server ?? Server())
        _port = State(initialValue: String(server?.port ?? 22))
        _country = State(initialValue: server?.location?.countryCode ?? "")
        _city = State(initialValue: server?.location?.city ?? "")
        _latitude = State(initialValue: point.map { String($0.latitude) } ?? "")
        _longitude = State(initialValue: point.map { String($0.longitude) } ?? "")
        isNew = server == nil
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(isNew ? "Добавить сервер" : "Редактировать сервер")
                .font(.title2.weight(.semibold))

            Form {
                TextField("Название", text: $draft.name, prompt: Text(verbatim: "Web-сервер"))
                    .focused($nameFocused)
                TextField("Адрес", text: $draft.address, prompt: Text(verbatim: "server.example.com"))
                    .autocorrectionDisabled()
                TextField("Порт SSH", text: $port)
                TextField("Заметки", text: $draft.notes, prompt: Text("Необязательно"), axis: .vertical)
                    .lineLimit(3...5)
                Picker("Страна", selection: $country) {
                    Text("Место не указано").tag("")
                    ForEach(countryOptions, id: \.self) { code in
                        Text(countryName(code)).tag(code)
                    }
                }
                if !country.isEmpty {
                    TextField("Город", text: $city, prompt: Text("Необязательно"))
                    DisclosureGroup("Точная метка") {
                        TextField("Широта", text: $latitude, prompt: Text("Необязательно"))
                        TextField("Долгота", text: $longitude, prompt: Text("Необязательно"))
                    }
                }
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Сохранить", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .frame(width: 410)
        .padding(24)
        .onAppear { nameFocused = true }
    }

    private func submit() {
        do {
            guard let port = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw CatalogError.invalidPort
            }
            var server = draft
            server.sshPort = port == 22 ? nil : port
            server.location = try location()
            try save(server)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private var countryOptions: [String] {
        var codes = Set(WorldGeography.bundled?.countries.keys.map { $0 } ?? Locale.Region.isoRegions.map(\.identifier))
        if !country.isEmpty { codes.insert(country) }
        return codes.sorted { countryName($0).localizedStandardCompare(countryName($1)) == .orderedAscending }
    }

    private func countryName(_ code: String) -> String {
        Locale(identifier: "ru_RU").localizedString(forRegionCode: code) ?? code
    }

    private func location() throws -> ServerLocation? {
        guard !country.isEmpty else { return nil }
        let lat = latitude.trimmingCharacters(in: .whitespacesAndNewlines)
        let lon = longitude.trimmingCharacters(in: .whitespacesAndNewlines)
        if lat.isEmpty && lon.isEmpty {
            return ServerLocation(countryCode: country, city: city, point: nil)
        }
        guard let lat = Double(lat.replacingOccurrences(of: ",", with: ".")),
              let lon = Double(lon.replacingOccurrences(of: ",", with: "."))
        else { throw CatalogError.invalidCoordinates }
        return ServerLocation(countryCode: country, city: city,
                              point: GeographicPoint(latitude: lat, longitude: lon))
    }
}
