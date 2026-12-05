import SwiftUI

struct ServerOverviewView: View {
    private enum Section: String { case overview = "Обзор", files = "Файлы" }

    let server: Server
    @State private var section: Section = .overview
    @State private var showLogin = false
    @State private var session: SSHConnection?
    @State private var sessionWatcher: Task<Void, Never>?
    @State private var files: ServerFiles?
    @State private var overview: ServerOverview?
    @State private var refreshTask: Task<Void, Never>?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if session != nil {
                    Picker("Раздел", selection: $section) {
                        Text(Section.overview.rawValue).tag(Section.overview)
                        Text(Section.files.rawValue).tag(Section.files)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 175)
                } else {
                    Text("Обзор").font(.title2.weight(.semibold))
                }
                Spacer()
                if session != nil {
                    if section == .overview {
                        Button("Обновить", systemImage: "arrow.clockwise", action: refresh)
                            .disabled(refreshTask != nil)
                    }
                    Button("Отключиться", action: disconnect)
                } else {
                    Button("Подключиться по SSH", systemImage: "network") { showLogin = true }
                        .buttonStyle(.borderedProminent)
                }
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
            }

            if section == .files, let files {
                ServerFilesView(files: files)
            } else {
                overviewContent
            }
        }
        .sheet(isPresented: $showLogin) {
            SSHLoginView(server: server, didConnect: connected)
        }
        .onDisappear(perform: disconnect)
    }

    @ViewBuilder
    private var overviewContent: some View {
        if refreshTask != nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Получаю данные сервера").foregroundStyle(.secondary)
            }
        }
        if let overview {
            metrics(overview)
            disks(overview)
            processes(overview)
            Text("Обновлено \(overview.fetchedAt.formatted(date: .omitted, time: .standard))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func metrics(_ overview: ServerOverview) -> some View {
        GroupBox {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                metric("Операционная система", overview.os)
                metric("Время работы", Self.uptime(overview.uptime))
                metric("Нагрузка за 1, 5, 15 мин", overview.load.map {
                    $0.formatted(.number.precision(.fractionLength(2)))
                }.joined(separator: " / "))
                metric("Память", Self.bytes(overview.memoryTotal - overview.memoryAvailable) + " / " + Self.bytes(overview.memoryTotal))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(5)
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Text(value).monospacedDigit().textSelection(.enabled)
        }
    }

    private func disks(_ overview: ServerOverview) -> some View {
        GroupBox("Диски") {
            VStack(alignment: .leading, spacing: 8) {
                if overview.disks.isEmpty {
                    Text("Локальные файловые системы не обнаружены в выводе.").foregroundStyle(.secondary)
                }
                ForEach(overview.disks) { disk in
                    HStack {
                        Text(disk.mount).font(.body.monospaced()).textSelection(.enabled)
                        Spacer()
                        Text(Self.bytes(disk.used) + " / " + Self.bytes(disk.total))
                            .monospacedDigit()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(5)
        }
    }

    private func processes(_ overview: ServerOverview) -> some View {
        GroupBox("Процессы") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(ServerOverview.Service.allCases) { service in
                    let found = overview.services.contains(service)
                    HStack {
                        Text(service.rawValue)
                        Spacer()
                        Label(found ? "Обнаружен" : "Не найден", systemImage: found ? "checkmark.circle" : "minus.circle")
                            .foregroundStyle(found ? Color.teal : Color.secondary)
                    }
                }
            }
            .padding(5)
        }
    }

    private func connected(_ connection: SSHConnection) {
        session = connection
        files = ServerFiles(connection: connection)
        sessionWatcher = Task {
            await connection.waitForClose()
            guard !Task.isCancelled else { return }
            disconnect()
            errorMessage = SSHFailure.connectionLost.localizedDescription
        }
        refresh()
    }

    private func refresh() {
        guard refreshTask == nil, let session else { return }
        errorMessage = nil
        refreshTask = Task {
            defer { if !Task.isCancelled { refreshTask = nil } }
            do {
                let snapshot = try await session.loadOverview()
                try Task.checkCancellation()
                overview = snapshot
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func disconnect() {
        refreshTask?.cancel()
        refreshTask = nil
        sessionWatcher?.cancel()
        sessionWatcher = nil
        files?.close()
        files = nil
        session?.close()
        session = nil
        section = .overview
    }

    private static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .binary)
    }

    private static func uptime(_ seconds: Int64) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: TimeInterval(seconds)) ?? "\(seconds) с"
    }
}

private struct SSHLoginView: View {
    let server: Server
    let didConnect: (SSHConnection) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var passwordFocused: Bool
    @State private var password = ""
    @State private var newFingerprint: String?
    @State private var errorMessage: String?
    @State private var loginTask: Task<Void, Never>?

    private var endpoint: String {
        let host = server.address.contains(":") ? "[\(server.address)]" : server.address
        return "\(host):\(server.port)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Подключение по SSH").font(.title2.weight(.semibold))
            Text("root@\(endpoint)").font(.body.monospaced()).foregroundStyle(.secondary)
            SecureField("Пароль root", text: $password)
                .focused($passwordFocused)
                .disabled(loginTask != nil)

            if let newFingerprint {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Первое подключение", systemImage: "key")
                        .font(.headline)
                    Text(newFingerprint).font(.caption.monospaced()).textSelection(.enabled)
                    Text("Сверьте этот отпечаток через уже доверенный доступ к серверу.")
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if loginTask != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(newFingerprint == nil ? "Войти" : "Отпечаток совпадает. Войти", action: logIn)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(newFingerprint == nil ? .defaultAction : nil)
                    .disabled(password.isEmpty || loginTask != nil)
            }
        }
        .frame(width: 440)
        .padding(24)
        .onAppear { passwordFocused = true }
        .onDisappear {
            loginTask?.cancel()
            password = ""
        }
    }

    private func logIn() {
        guard loginTask == nil, !password.isEmpty else { return }
        let preference = "SSHHostFingerprints"
        let endpoint = endpoint.lowercased()
        var fingerprints = UserDefaults.standard.dictionary(forKey: preference) as? [String: String] ?? [:]
        if let newFingerprint {
            fingerprints[endpoint] = newFingerprint
            UserDefaults.standard.set(fingerprints, forKey: preference)
        }
        let trustedFingerprint = fingerprints[endpoint]
        let password = password
        newFingerprint = nil
        errorMessage = nil

        loginTask = Task {
            defer { loginTask = nil }
            do {
                let connection = try await SSHConnection.connect(
                    address: server.address, port: server.port, password: password, trustedFingerprint: trustedFingerprint
                )
                guard !Task.isCancelled else {
                    connection.close()
                    return
                }
                self.password = ""
                didConnect(connection)
                dismiss()
            } catch SSHFailure.unknownHost(let fingerprint) {
                if !Task.isCancelled { newFingerprint = fingerprint }
            } catch {
                guard !Task.isCancelled else { return }
                self.password = ""
                errorMessage = error.localizedDescription
                passwordFocused = true
            }
        }
    }
}
