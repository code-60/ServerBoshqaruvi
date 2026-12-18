import SwiftUI

struct OperationsView: View {
    let module, title, symbol: String
    let server: Server
    let connection: SSHConnection
    @Binding var changing: Bool
    @Environment(\.colorScheme) private var scheme
    @State private var response: OperationsResponse?
    @State private var sheet: OperationsResponse.Action?
    @State private var loading = false
    @State private var query = ""
    @State private var message: String?
    @State private var error: String?
    private var colors: DashboardColors { DashboardColors(scheme) }

    private func matches(_ title: String, _ subtitle: String) -> Bool {
        query.isEmpty || (title + " " + subtitle).localizedCaseInsensitiveContains(query)
    }

    private var actions: [OperationsResponse.Action] {
        (response?.actions ?? []).filter { matches($0.title, $0.hint) }
    }

    private var items: [OperationsResponse.Item] {
        (response?.items ?? []).filter { matches($0.title, $0.subtitle) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text(title).font(.system(size: 29, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if loading || changing { ProgressView().controlSize(.small) }
                Button("Обновить", systemImage: "arrow.clockwise") { Task { await refresh() } }
                    .buttonStyle(DashboardActionStyle(colors: colors))
                    .labelStyle(.iconOnly).help("Обновить").disabled(loading || changing)
            }
            if let error { notice(error, color: colors.error, icon: "exclamationmark.triangle") }
            if let message { notice(message, color: colors.success, icon: "checkmark.circle") }
            if let warning = response?.warning, !warning.isEmpty {
                notice(warning, color: colors.chartGold, icon: "lock")
            }
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(colors.secondary)
                TextField("Поиск по разделу", text: $query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button("Очистить", systemImage: "xmark.circle.fill") { query = "" }
                        .buttonStyle(.plain).labelStyle(.iconOnly)
                }
            }.padding(10).background(colors.raised, in: RoundedRectangle(cornerRadius: 8))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if !actions.isEmpty {
                        Text("Действия").font(.headline)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 238), spacing: 10)], spacing: 10) {
                            ForEach(actions) { action in
                                Button { sheet = action } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: symbol).foregroundStyle(colors.marker)
                                        Text(action.title).fontWeight(.medium).multilineTextAlignment(.leading)
                                        Spacer(minLength: 0)
                                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(colors.secondary)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                                    .padding(.horizontal, 14).padding(.vertical, 9)
                                    .background(DashboardPlate(colors: colors, emphasized: true))
                                    .contentShape(Rectangle())
                                }.buttonStyle(.plain).help(action.hint)
                            }
                        }.disabled(loading || changing)
                    }
                    if !items.isEmpty {
                        Text("На сервере").font(.headline).padding(.top, 5)
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(item.title).fontWeight(.semibold)
                                Text(item.subtitle).foregroundStyle(colors.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14).background(DashboardPlate(colors: colors))
                        }
                    } else if actions.isEmpty && response != nil {
                        Text(query.isEmpty ? "Нет доступных компонентов" : "Ничего не найдено")
                            .foregroundStyle(colors.secondary)
                    }
                }.padding(.trailing, 6)
            }
        }
        .task { await refresh() }
        .sheet(item: $sheet) { action in
            OperationForm(server: server, connection: connection, module: module, action: action,
                          busy: $changing) { result, failure in
                message = result
                error = failure
                sheet = nil
                await refresh(preserveResult: true)
            }
        }
    }

    private func notice(_ text: String, color: Color, icon: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
            if text.count < 100 && !text.contains("\n") {
                Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    Text(verbatim: text).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 110, alignment: .topLeading)
            }
        }.foregroundStyle(color).textSelection(.enabled)
    }

    private func refresh(preserveResult: Bool = false) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if !preserveResult { error = nil; message = nil }
        do {
            response = try await connection.operations(module)
        } catch let failure {
            response = nil
            error = [error, failure.localizedDescription].compactMap { $0 }.joined(separator: "\n")
        }
    }
}

struct OperationForm: View {
    let server: Server
    let connection: SSHConnection
    let module: String
    let action: OperationsResponse.Action
    @Binding var busy: Bool
    let finished: (_ message: String?, _ error: String?) async -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var values: [String: String] = [:]
    @State private var confirming = false
    private var colors: DashboardColors { DashboardColors(scheme) }

    private var parameters: [String: String] {
        Dictionary(uniqueKeysWithValues: action.fields.map { ($0.key, values[$0.key] ?? $0.initial) })
    }

    private var complete: Bool {
        action.fields.allSatisfy { field in
            field.optional == true || !(values[field.key] ?? field.initial).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func submit(_ payload: [String: String]) async {
        defer { busy = false }
        do {
            let result = try await connection.operations(module, action: action.id, values: payload)
            await finished(result.message, nil)
        } catch let failure as HostingError {
            await finished(nil, failure.localizedDescription)
        } catch {
            await finished(nil, "Сервер не подтвердил результат. Проверьте состояние перед повторной попыткой.")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(action.title).font(.title2.weight(.semibold))
            Label(server.name + " · " + server.endpoint, systemImage: "server.rack")
                .foregroundStyle(colors.marker).textSelection(.enabled)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(action.hint).foregroundStyle(colors.secondary).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(action.fields, id: \.key) { field in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(field.title + (field.optional == true ? " · необязательно" : "")).fontWeight(.medium)
                            if confirming || field.kind == "fixed" {
                                let value = values[field.key] ?? field.initial
                                Text(verbatim: value.isEmpty ? "—" : field.kind == "secret" ? "••••••••" : value)
                                    .font(.body.monospaced()).textSelection(.enabled)
                            } else {
                                editor(field)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
            }
            Divider()
            HStack {
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                if busy { ProgressView().controlSize(.small); Text("Выполняется…") }
                Spacer()
                if confirming {
                    Button("Назад") { confirming = false }
                    Button("Выполнить") {
                        let payload = parameters
                        busy = true
                        Task { await submit(payload) }
                    }.buttonStyle(DashboardActionStyle(colors: colors, prominent: true))
                } else {
                    Button("Проверить параметры") { confirming = true }
                        .buttonStyle(DashboardActionStyle(colors: colors, prominent: true))
                        .disabled(!complete)
                }
            }.disabled(busy)
        }.padding(22).frame(width: 520, height: 490).interactiveDismissDisabled(busy)
    }

    @ViewBuilder private func editor(_ field: OperationsResponse.Field) -> some View {
        let binding = Binding(get: { values[field.key] ?? field.initial }, set: { values[field.key] = $0 })
        switch field.kind {
        case "choice":
            Picker(field.title, selection: binding) {
                if field.optional == true { Text("Не выбрано").tag("") }
                ForEach(field.options ?? [], id: \.self) { Text(verbatim: $0).tag($0) }
            }.labelsHidden()
        case "secret":
            SecureField(field.title, text: binding).textFieldStyle(.roundedBorder)
        case "multiline":
            TextEditor(text: binding).font(.body.monospaced()).frame(height: 95).accessibilityLabel(field.title)
        default:
            TextField(field.title, text: binding).textFieldStyle(.roundedBorder)
        }
    }
}
