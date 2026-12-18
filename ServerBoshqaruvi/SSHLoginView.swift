import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SSHLoginView: View {
    let server: Server
    let didConnect: (SSHConnection) -> Void

    private enum Source: Equatable {
        case manual, saved, file(URL)
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @FocusState private var passwordFocused: Bool
    @State private var password = ""
    @State private var source = Source.manual
    @State private var hasSaved = false
    @State private var remember = false
    @State private var confirmForget = false
    @State private var newFingerprint: String?
    @State private var errorMessage: String?
    @State private var loginTask: Task<Void, Never>?
    @State private var pendingConnection: SSHConnection?
    @State private var ready = false

    private let files = SSHPasswordFile.local
    private let preference = "SSHHostFingerprints"
    private var endpoint: String { server.endpoint.lowercased() }
    private var colors: DashboardColors { DashboardColors(scheme) }
    private var trusted: String? {
        (UserDefaults.standard.dictionary(forKey: preference) as? [String: String])?[endpoint]
    }
    private var busy: Bool { loginTask != nil || !ready }
    private var fileType: UTType { UTType(filenameExtension: "sbpass") ?? .data }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 23, weight: .medium))
                    .foregroundStyle(colors.marker)
                    .frame(width: 44, height: 44)
                    .background(colors.selection, in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 3) {
                    Text(server.name).font(.title3.weight(.semibold)).lineLimit(1)
                    Text("root@\(server.endpoint)")
                        .font(.callout.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(server.endpoint)
                }
                Spacer(minLength: 8)
                Text("SSH").font(.caption.monospaced().weight(.semibold)).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Подключение по SSH, \(server.name), root@\(server.endpoint)")

            if pendingConnection == nil {
                credentials.disabled(busy)
                if let newFingerprint {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Первое подключение", systemImage: "key").font(.headline)
                        Text(newFingerprint).font(.caption.monospaced()).textSelection(.enabled)
                        Text("Сверьте отпечаток через уже доверенный доступ к серверу.")
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .foregroundStyle(colors.error)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                if let connection = pendingConnection {
                    Button("Продолжить без сохранения") {
                        pendingConnection = nil
                        finish(connection)
                    }.buttonStyle(.borderedProminent)
                } else {
                    Button(newFingerprint == nil ? "Войти" : "Отпечаток совпадает. Войти", action: logIn)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(newFingerprint == nil ? .defaultAction : nil)
                        .disabled(busy || (source == .manual && password.isEmpty))
                }
            }
        }
        .frame(width: 438)
        .padding(24)
        .task {
            hasSaved = await files.contains(server.id)
            if hasSaved && trusted != nil { source = .saved }
            ready = true
            passwordFocused = source == .manual
        }
        .confirmationDialog("Забыть пароль на этом Mac?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Забыть пароль", role: .destructive, action: forget)
        } message: {
            Text("Локальный файл и ключ будут удалены. Сохранённые копии больше не откроются. Пароль на сервере останется прежним.")
        }
        .onDisappear {
            loginTask?.cancel()
            pendingConnection?.close()
            password = ""
        }
    }

    @ViewBuilder private var credentials: some View {
        VStack(alignment: .leading, spacing: 10) {
            if source == .manual {
                SecureField("Пароль root", text: $password)
                    .focused($passwordFocused)
                    .controlSize(.large)
                Toggle(hasSaved ? "Заменить сохранённый пароль" : "Сохранить пароль в файл на этом Mac",
                       isOn: $remember)
                if remember {
                    Text(hasSaved
                         ? "После входа прежние копии файла перестанут открываться."
                         : "После входа приложение зашифрует пароль. Ключ останется в Связке ключей этого Mac.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "doc.badge.lock").foregroundStyle(colors.marker).font(.title2)
                    VStack(alignment: .leading, spacing: 3) {
                        if case .file(let url) = source {
                            Text(url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                        } else {
                            Text("Пароль сохранён на этом Mac").font(.headline)
                        }
                        Text("Зашифрованный файл · Связка ключей").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Ввести вручную") { select(.manual) }
                }
                .padding(12)
                .background(DashboardPlate(colors: colors))
            }
            if hasSaved || trusted != nil {
                HStack {
                    if hasSaved && source != .saved && trusted != nil {
                        Button("Сохранённый пароль") { select(.saved) }.buttonStyle(.link)
                    }
                    Spacer()
                    Menu("Файл пароля", systemImage: "key") {
                        if trusted != nil {
                            Button("Выбрать файл…", systemImage: "folder", action: chooseFile)
                        }
                        if hasSaved {
                            Button("Сохранить копию…", systemImage: "square.and.arrow.up", action: exportFile)
                        }
                        if hasSaved || source != .manual {
                            Divider()
                            Button("Забыть пароль…", systemImage: "trash", role: .destructive) { confirmForget = true }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
        }
    }

    private func select(_ value: Source) {
        password = ""
        newFingerprint = nil
        errorMessage = nil
        source = value
        remember = false
        passwordFocused = value == .manual
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.title = "Выберите зашифрованный файл пароля"
        panel.message = "Подойдёт файл .sbpass, сохранённый для этой записи на этом Mac."
        panel.allowedContentTypes = [fileType]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { select(.file(url)) }
    }

    private func exportFile() {
        let panel = NSSavePanel()
        panel.title = "Сохранить копию файла пароля"
        panel.message = "Копия откроется только с ключом этой записи на этом Mac."
        panel.allowedContentTypes = [fileType]
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = "SSH-\(server.id.uuidString.prefix(8))"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        errorMessage = nil
        loginTask = Task {
            defer { loginTask = nil }
            do { try await files.copy(id: server.id, to: url) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    private func forget() {
        loginTask = Task {
            defer { loginTask = nil }
            do {
                try await files.forget(id: server.id)
                hasSaved = false
                select(.manual)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func finish(_ connection: SSHConnection) {
        didConnect(connection)
        dismiss()
    }

    private func logIn() {
        guard !busy, source != .manual || !password.isEmpty else { return }
        let fingerprint = newFingerprint ?? trusted
        newFingerprint = nil
        errorMessage = nil
        loginTask = Task {
            defer { loginTask = nil }
            do {
                let secret: String
                switch source {
                case .manual:
                    secret = password
                case .saved, .file:
                    guard let fingerprint else { throw SSHFailure.invalidHostKey }
                    var url: URL?
                    if case .file(let selected) = source { url = selected }
                    secret = try await files.load(id: server.id, endpoint: endpoint, fingerprint: fingerprint, from: url)
                }
                try Task.checkCancellation()
                let connection = try await SSHConnection.connect(
                    address: server.address, port: server.port, password: secret, trustedFingerprint: fingerprint
                )
                guard !Task.isCancelled, let fingerprint else {
                    connection.close()
                    return
                }
                var all = UserDefaults.standard.dictionary(forKey: preference) as? [String: String] ?? [:]
                all[endpoint] = fingerprint
                UserDefaults.standard.set(all, forKey: preference)
                password = ""
                if remember && source == .manual {
                    do {
                        try await files.save(password: secret, id: server.id, endpoint: endpoint, fingerprint: fingerprint)
                    } catch {
                        guard !Task.isCancelled else { connection.close(); return }
                        pendingConnection = connection
                        errorMessage = "Вход выполнен. Сохранить пароль не удалось. " + error.localizedDescription
                        return
                    }
                }
                guard !Task.isCancelled else { connection.close(); return }
                finish(connection)
            } catch SSHFailure.unknownHost(let fingerprint) {
                if !Task.isCancelled { newFingerprint = fingerprint }
            } catch {
                guard !Task.isCancelled else { return }
                select(.manual)
                errorMessage = error.localizedDescription
            }
        }
    }
}
