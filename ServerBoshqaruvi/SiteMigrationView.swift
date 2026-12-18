import SwiftUI

extension Server {
    func migrationExclusionKey(_ site: HostingResponse.Site) -> String {
        SiteMigrationReport.exclusionKey(serverID: id, endpoint: endpoint, site: site.name)
    }
}

struct SiteMigrationView: View {
    private enum Page: String, CaseIterable {
        case site = "Сайт", ssl = "SSL", checks = "Проверки", rollback = "Откат"
    }

    let server: Server
    let selected: HostingResponse.Site
    let connection: SSHConnection
    @AppStorage private var excluded: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var page = Page.site
    @State private var report: SiteMigrationReport?
    @State private var error: String?
    @State private var revision = 0

    private var colors: DashboardColors { DashboardColors(scheme) }
    private var loading: Bool { report == nil && error == nil }

    init(server: Server, selected: HostingResponse.Site, connection: SSHConnection) {
        self.server = server
        self.selected = selected
        self.connection = connection
        _excluded = AppStorage(wrappedValue: false, server.migrationExclusionKey(selected))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Подготовка переноса").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Label("Только чтение", systemImage: "eye").font(.callout).foregroundStyle(colors.marker)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: selected.name).font(.headline)
                Text(verbatim: server.name + " · " + server.endpoint)
                    .font(.callout).foregroundStyle(colors.secondary)
            }
            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            .help([selected.name, server.name, server.endpoint].joined(separator: "\n"))
            Picker("Подготовка переноса", selection: $page) {
                ForEach(Page.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
            }
            .pickerStyle(.segmented).labelsHidden()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if excluded {
                        Label("Сайт остаётся в списке и исключён из очереди на этом Mac.",
                              systemImage: "minus.circle").foregroundStyle(colors.chartGold)
                    }
                    switch page {
                    case .site, .ssl:
                        if let error {
                            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(colors.error)
                        } else if let report {
                            if page == .site { siteSummary(report) } else { certificates(report) }
                        } else {
                            ProgressView("Сверяю сайты и SSL…").frame(maxWidth: .infinity).padding(.top, 42)
                        }
                    case .checks: checks
                    case .rollback: rollback
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(.trailing, 8)
            }
            .id(page)

            Divider()
            HStack(spacing: 10) {
                Toggle("Исключить из переноса", isOn: $excluded)
                    .toggleStyle(.checkbox)
                    .help("Выбор хранится только на этом Mac. Файлы, DNS и SSL сохраняются без изменений.")
                Spacer()
                Button("Сверить ещё раз", systemImage: "arrow.clockwise") {
                    report = nil
                    error = nil
                    page = .site
                    revision += 1
                }
                .disabled(loading)
                .buttonStyle(DashboardActionStyle(colors: colors))
                Button("Закрыть") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(DashboardActionStyle(colors: colors))
            }
        }
        .frame(width: 540, height: 420)
        .padding(22)
        .background(colors.background)
        .foregroundStyle(colors.text)
        .tint(colors.accent)
        .task(id: revision) { await compare() }
    }

    private func compare() async {
        do {
            let sites = try await connection.manage(.init(action: .sites))
            try Task.checkCancellation()
            let ssl = try await connection.manage(.init(action: .certificates))
            try Task.checkCancellation()
            report = SiteMigrationReport(selected: selected, sites: sites, certificates: ssl)
        } catch {
            if !Task.isCancelled { self.error = "Не удалось завершить сверку. " + error.localizedDescription }
        }
    }

    @ViewBuilder private func siteSummary(_ report: SiteMigrationReport) -> some View {
        let issues = report.issues
        section(issues.isEmpty ? "Сверка конфигурации" : "Что мешает переносу",
                symbol: issues.isEmpty ? "list.bullet.clipboard" : "exclamationmark.triangle",
                tint: issues.isEmpty ? colors.marker : colors.chartGold) {
            if issues.isEmpty {
                Text("В проверенных полях расхождений нет. До пилота нужны ручные проверки и репетиция на копии.")
            }
            ForEach(issues, id: \.self) { issue in
                Label(issue.rawValue, systemImage: "minus").labelStyle(.titleAndIcon)
            }
            Text("Сверено " + report.checkedAt.formatted(date: .abbreviated, time: .standard))
                .font(.caption.monospacedDigit()).foregroundStyle(colors.secondary)
        }
        if let site = report.site {
            section("Виртуальный хост", symbol: "globe") {
                info("Каталог", site.path.isEmpty ? "Не определён" : site.path)
                info("Псевдонимы", site.aliases.isEmpty ? "Не найдены" : site.aliases.joined(separator: ", "))
                info("Веб-сервер", site.engine)
                info("Обработчик", site.phpLabel)
                info("Сертификат", site.sslLabel)
            }
        }
        Text("Проверены настройки на диске. Работа PHP и доступность сайта по имени требуют отдельной проверки.")
            .foregroundStyle(colors.secondary)
    }

    @ViewBuilder private func certificates(_ report: SiteMigrationReport) -> some View {
        if report.issues.contains(where: { [.ambiguous, .incomplete, .inconsistent, .changed, .names].contains($0) }) {
            Label("Данные требуют уточнения. Проверьте замечания на вкладке «Сайт».",
                  systemImage: "exclamationmark.triangle").foregroundStyle(colors.chartGold)
        }
        Text("Привязки в конфигурации · \(report.linked.count)").font(.headline)
        if report.linked.isEmpty {
            Label("Привязка не найдена", systemImage: "questionmark.circle").foregroundStyle(colors.chartGold)
        }
        ForEach(report.linked) { cert in certificate(cert) }
        if !report.additional.isEmpty {
            Text("Другие выпуски для этих имён · \(report.additional.count)").font(.headline)
            Text("Совпадение имени не подтверждает привязку. Проверьте другие службы и продление каждого выпуска.")
                .foregroundStyle(colors.secondary)
            ForEach(report.additional) { cert in certificate(cert) }
        }
        Text("SHA-256 относится к текущему файлу. В исходной карточке нет отпечатка для сравнения. Выдачу по SNI нужно проверить отдельно.")
            .foregroundStyle(colors.secondary)
    }

    private func certificate(_ cert: HostingResponse.Certificate) -> some View {
        let site = report?.site ?? selected
        let uncovered = ([site.name] + site.aliases).filter { !cert.covers($0) }
        let now = Date.now.timeIntervalSince1970
        return section(cert.name, symbol: "seal") {
            info("Имена", cert.domains.isEmpty ? "Не определены" : cert.domains.joined(separator: ", "))
            info("Срок действия", cert.period)
            info("Связанные сайты", cert.linkedSites.isEmpty ? "Не найдены" : cert.linkedSites.joined(separator: ", "))
            if now < cert.starts || now >= cert.expires {
                Label(now < cert.starts ? "Срок ещё не начался" : "Срок истёк", systemImage: "clock")
                    .foregroundStyle(colors.error)
            }
            if !uncovered.isEmpty {
                Label("Без покрытия · " + uncovered.joined(separator: ", "), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(colors.chartGold)
            }
            Text("SHA-256 · " + cert.id).font(.caption.monospaced()).foregroundStyle(colors.secondary)
        }
    }

    private var checks: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Требуют подтверждения владельца").font(.headline)
            section("1. Выбор пилота", symbol: "globe") {
                Text("Подтвердите низкую критичность сайта и DNS для каждого имени. Начните с основного Apache и одного выпуска SSL.")
                Text("Для каждого имени сверьте SNI, цепочку доверия, срок и SHA-256 с привязанным выпуском. Проверьте результат последнего продления и кто за него отвечает.")
            }
            section("2. Изолированная копия", symbol: "archivebox") {
                Text("Восстановите файлы, БД и конфигурации из независимой копии. Сверьте владельцев, группы, права и время изменения. Проверьте правила Nginx и Apache, PHP, задания и зависимости от панели.")
                Text("Для каждого имени откройте вложенную страницу напрямую. Проверьте переход на HTTPS и ответ 404 для отсутствующего ресурса.")
                Text("Если сайт использует отдельный API, проверьте вход и выход на тестовых данных. Повторите вход после сбоя и восстановления API.")
            }
            section("3. Условия передачи", symbol: "hand.raised") {
                Text("Нужно отдельное согласование пилота. Если прежняя панель может перезаписать сайт, остановитесь. Сохраните действующий HTTPS. Одновременно допустим только один механизм продления.")
            }
        }
    }

    private var rollback: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("План возврата для будущего пилота").font(.headline)
            section("До переключения", symbol: "doc.on.doc") {
                Text("Зафиксируйте конфигурации, маршрут Apache и PHP, сертификат и механизм продления. Сверьте исходные файлы повторно. При расхождении остановитесь.")
            }
            section("При сбое", symbol: "arrow.uturn.backward") {
                Text("Остановите переключение. Верните прежнюю конфигурацию, привязку SSL и единственного ответственного за продление. Сохраните новые данные сайта и БД.")
            }
            section("Проверка возврата", symbol: "checklist") {
                Text("Для всех имён и соседних сайтов сверьте ответы HTTP и API, работу PHP и БД, TLS с SNI. До подтверждения продления и приёмки владельцем остальные сайты не переносите.")
            }
        }
    }

    private func info(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).foregroundStyle(colors.secondary).frame(width: 118, alignment: .leading)
            Text(verbatim: value).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func section<Content: View>(_ title: String, symbol: String, tint: Color? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol).font(.headline).foregroundStyle(tint ?? colors.marker)
                .accessibilityAddTraits(.isHeader)
            content().fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout).padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DashboardPlate(colors: colors))
    }
}
