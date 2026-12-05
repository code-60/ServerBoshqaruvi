import SwiftUI

struct ServerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State private var draft: Server
    @State private var port: String
    @State private var errorMessage: String?
    private let isNew: Bool
    private let save: (Server) throws -> Void

    init(server: Server?, save: @escaping (Server) throws -> Void) {
        _draft = State(initialValue: server ?? Server())
        _port = State(initialValue: String(server?.port ?? 22))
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
            try save(server)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
