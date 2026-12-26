import SwiftUI
import UniformTypeIdentifiers
import QueryCore

/// Resultado em exibição. `version` muda a cada carga, para a grade saber quando redesenhar.
struct Shown {
    var columns: [Column], rows: [[Cell]], hasMore: Bool, ms: Int, executedSQL: String, warning: String?
    let sql: String, env: Env
    var version = UUID(), moreError: String?
}
enum Outcome { case ok(Shown), failed(QueryError) }
enum TableList { case idle, loading, loaded([TableInfo], Bool), failed(String) }

@MainActor final class AppModel: ObservableObject {
    static let page = 500
    @Published var data = AppData() { didSet { if loaded { scheduleSave(); if oldValue.env != data.env { envChanged() } } } }
    @Published private(set) var outcomes: [UUID: Outcome] = [:]
    @Published private(set) var running: [UUID: Task<Void, Never>] = [:]
    @Published var showEnvs = false
    @Published var search = "" { didSet { if search != oldValue { searchTables(delay: 350) } } }
    @Published private(set) var tables = TableList.idle
    @Published var selectedTable: String? { didSet { if selectedTable != oldValue { loadStructure() } } }
    @Published private(set) var structure: TableStructure?
    @Published private(set) var structureError: String?
    let editor = EditorHandle()
    private let store: Store, tokens = ProtheusTokens(), dictionaries = DictionaryCache()
    private var loaded = false, saveTask: Task<Void, Never>?, saveFailed = false
    private var tablesTask: Task<Void, Never>?, structureTask: Task<Void, Never>?

    init() {
        // MEUQUERY_DIR: só para testes, usa outra pasta e outro item do Keychain.
        if let d = ProcessInfo.processInfo.environment["MEUQUERY_DIR"] {
            store = Store(directory: URL(fileURLWithPath: d), service: "local.meuquery.teste")
        } else {
            store = Store(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Meu Query"), service: "local.meuquery")
        }
    }
    func start() async {
        guard !loaded else { return }
        var (d, warning) = store.load()
        if d.sheets.isEmpty { d.sheets = [Sheet(name: "Consulta 1")] }
        if !d.sheets.contains(where: { $0.id == d.activeSheet }) { d.activeSheet = d.sheets[0].id }
        data = d; loaded = true
        if data.envs.isEmpty { showEnvs = true } else { searchTables() }
        if let warning { await Dialogs.info("Atenção ao abrir os dados salvos", warning) }
    }

    // MARK: Gravação

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { try? await Task.sleep(for: .milliseconds(600)); if !Task.isCancelled { saveNow() } }
    }
    func saveNow() {
        saveTask?.cancel()
        guard loaded else { return }
        do { try store.save(data); saveFailed = false }
        catch {
            guard !saveFailed else { return }
            saveFailed = true
            Task { await Dialogs.info("Não foi possível salvar", error.localizedDescription) }
        }
    }

    // MARK: Abas

    var sheetIndex: Int? { data.sheets.firstIndex { $0.id == data.activeSheet } }
    var sheet: Sheet? { sheetIndex.map { data.sheets[$0] } }
    func setSQL(_ s: String, for id: UUID) { if let i = data.sheets.firstIndex(where: { $0.id == id }), data.sheets[i].sql != s { data.sheets[i].sql = s } }

    private func open(_ s: Sheet) {
        // A aba vazia em uso é aproveitada.
        var d = data
        if let i = sheetIndex, d.sheets[i].sql.isEmpty, d.sheets[i].saved == nil { outcomes[d.sheets[i].id] = nil; d.sheets[i] = s } else { d.sheets.append(s) }
        d.activeSheet = s.id; data = d
    }
    func newSheet() {
        let used = Set(data.sheets.map(\.name))
        let s = Sheet(name: (1...).lazy.map { "Consulta \($0)" }.first { !used.contains($0) }!)
        data.sheets.append(s); data.activeSheet = s.id
    }
    /// Alterações de uma consulta salva que ainda não foram gravadas nela.
    func isDirty(_ s: Sheet) -> Bool { s.saved.flatMap { id in data.saved.first { $0.id == id } }.map { $0.sql != s.sql } ?? false }
    func closeCurrent() async { if let sheet { await close(sheet) } }
    func close(_ s: Sheet) async {
        let unsaved = isDirty(s) || (s.saved == nil && !s.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        if unsaved, !(await Dialogs.confirm("Fechar “\(s.name)” sem salvar?", s.saved == nil ? "O texto da aba será perdido. O que já foi executado continua no histórico." : "A consulta salva fica como estava antes das alterações.", button: "Fechar sem salvar")) { return }
        guard let i = data.sheets.firstIndex(where: { $0.id == s.id }) else { return }
        running[s.id]?.cancel(); running[s.id] = nil; outcomes[s.id] = nil
        var d = data; d.sheets.remove(at: i)
        if d.sheets.isEmpty { d.sheets = [Sheet(name: "Consulta 1")] }
        if d.activeSheet == s.id { d.activeSheet = d.sheets[min(i, d.sheets.count - 1)].id }
        data = d
    }

    // MARK: Consultas salvas e histórico

    func saveQuery() async {
        guard let s = sheet else { return }
        if let q = s.saved, let i = data.saved.firstIndex(where: { $0.id == q }) { data.saved[i].sql = s.sql; return }
        guard !s.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return await Dialogs.info("Não há o que salvar", "A aba está vazia.") }
        guard let n = await Dialogs.text("Salvar consulta como", initial: s.name, button: "Salvar"), let i = data.sheets.firstIndex(where: { $0.id == s.id }) else { return }
        let q = SavedQuery(name: n, sql: data.sheets[i].sql)
        var d = data; d.saved.append(q); d.saved.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        d.sheets[i].saved = q.id; d.sheets[i].name = n; data = d
    }
    func openSaved(_ q: SavedQuery) {
        if let s = data.sheets.first(where: { $0.saved == q.id }) { data.activeSheet = s.id } else { open(Sheet(name: q.name, sql: q.sql, saved: q.id)) }
    }
    func renameSaved(_ q: SavedQuery) async {
        guard let n = await Dialogs.text("Renomear consulta", initial: q.name, button: "Renomear"), let i = data.saved.firstIndex(where: { $0.id == q.id }) else { return }
        var d = data; d.saved[i].name = n
        for k in d.sheets.indices where d.sheets[k].saved == q.id { d.sheets[k].name = n }
        d.saved.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }; data = d
    }
    func removeSaved(_ q: SavedQuery) async {
        guard await Dialogs.confirm("Excluir “\(q.name)”?", "Não dá para desfazer. Se ela estiver aberta numa aba, o texto continua lá.", button: "Excluir") else { return }
        var d = data; d.saved.removeAll { $0.id == q.id }
        for k in d.sheets.indices where d.sheets[k].saved == q.id { d.sheets[k].saved = nil }
        data = d
    }
    func openHistory(_ h: HistoryEntry) { open(Sheet(name: "Histórico \(h.date.formatted(date: .omitted, time: .shortened))", sql: h.sql)) }

    // MARK: Ambientes

    var env: Env? { data.env }
    func addEnv() -> UUID {
        let e = Env(name: data.envs.isEmpty ? "Desenvolvimento" : "Novo ambiente")
        data.envs.append(e); if data.activeEnv == nil { data.activeEnv = e.id }
        return e.id
    }
    func removeEnv(_ e: Env) async {
        guard await Dialogs.confirm("Excluir o ambiente “\(e.name)”?", "O endereço e a senha salvos nele serão apagados.", button: "Excluir") else { return }
        var d = data; d.envs.removeAll { $0.id == e.id }; if d.activeEnv == e.id { d.activeEnv = d.envs.first?.id }; data = d
    }
    private func connection(_ e: Env) -> any Connection { e.kind.isDatabase ? DatabaseConnection(env: e, cache: dictionaries) : RESTConnection(env: e, tokens: tokens) }
    func test(_ e: Env) async -> Result<ServerInfo, QueryError> {
        do { return .success(try await connection(e).info()) }
        catch let x as QueryError { return .failure(x) } catch { return .failure(QueryError(error.localizedDescription)) }
    }
    private func envChanged() {
        selectedTable = nil
        // Enquanto a tela de ambientes está aberta, cada letra digitada mudaria o ambiente.
        if !showEnvs { searchTables() }
    }
    func envsClosed() { searchTables() }

    // MARK: Tabelas

    func searchTables(delay: Int = 0) {
        tablesTask?.cancel()
        guard let env, !env.isIncomplete else { tables = .idle; return }
        let s = search.trimmingCharacters(in: .whitespaces)
        tablesTask = Task {
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard !Task.isCancelled else { return }
            if case .loaded = tables {} else { tables = .loading }
            do { let r = try await connection(env).tables(s); if !Task.isCancelled { tables = .loaded(r.items, r.hasMore) } }
            catch { if !Task.isCancelled { tables = .failed(error.localizedDescription) } }
        }
    }
    private func loadStructure() {
        structureTask?.cancel(); structure = nil; structureError = nil
        guard let a = selectedTable, let env else { return }
        structureTask = Task {
            do { let s = try await connection(env).structure(a); if !Task.isCancelled { structure = s } }
            catch { if !Task.isCancelled { structureError = error.localizedDescription } }
        }
    }
    func openSelect(_ alias: String) {
        guard let env else { return }
        if let s = structure, s.alias == alias { return open(Sheet(name: alias, sql: SQLText.select(s))) }
        Task {
            do { open(Sheet(name: alias, sql: SQLText.select(try await connection(env).structure(alias)))) }
            catch { await Dialogs.info("Não foi possível montar a consulta", error.localizedDescription) }
        }
    }

    // MARK: Execução

    func run() {
        guard !showEnvs, let s = sheet, running[s.id] == nil else { return }
        guard let env else { showEnvs = true; return }
        let sql = SQLText.statement(s.sql, selection: editor.selection)
        guard !sql.isEmpty else { outcomes[s.id] = .failed(QueryError("Escreva uma consulta para executar.")); return }
        let c = connection(env)
        running[s.id] = Task {
            let start = Date(); var rows: Int?
            do {
                let p = try await c.execute(sql, limit: Self.page, skip: 0)
                try Task.checkCancellation()
                rows = p.rows.count
                outcomes[s.id] = .ok(Shown(columns: p.columns, rows: p.rows, hasMore: p.hasMore, ms: p.ms, executedSQL: p.executedSQL, warning: SQLText.missingColumns(sql, received: p.columns), sql: sql, env: env))
            } catch {
                // Cancelada: quem cancelou já liberou a aba.
                if error is CancellationError || Task.isCancelled { return }
                outcomes[s.id] = .failed(error as? QueryError ?? QueryError(error.localizedDescription))
            }
            running[s.id] = nil
            var h = data.history.filter { $0.sql != sql || $0.env != env.name }
            h.insert(HistoryEntry(sql: sql, env: env.name, rows: rows, ms: Int(Date().timeIntervalSince(start) * 1000)), at: 0)
            data.history = Array(h.prefix(100))
        }
    }
    func loadMore() {
        guard let s = sheet, running[s.id] == nil, case .ok(let shown) = outcomes[s.id], shown.hasMore else { return }
        let c = connection(shown.env)
        running[s.id] = Task {
            var n = shown; n.moreError = nil
            do {
                let p = try await c.execute(shown.sql, limit: Self.page, skip: shown.rows.count)
                try Task.checkCancellation()
                n.rows += p.rows; n.hasMore = p.hasMore; n.ms = p.ms; n.version = UUID()
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                n.moreError = error.localizedDescription
            }
            outcomes[s.id] = .ok(n); running[s.id] = nil
        }
    }
    func cancel() { if let id = sheet?.id { running[id]?.cancel(); running[id] = nil } }

    func exportCSV() {
        guard let s = sheet, case .ok(let r) = outcomes[s.id] else { NSSound.beep(); return }
        let p = NSSavePanel(); p.allowedContentTypes = [.commaSeparatedText]
        p.nameFieldStringValue = s.name.replacingOccurrences(of: "[/:]", with: "-", options: .regularExpression) + ".csv"
        if r.hasMore { p.message = "Só as \(r.rows.count) linhas já carregadas serão exportadas." }
        let titles = UserDefaults.standard.bool(forKey: "titulos")
        let write: (NSApplication.ModalResponse) -> Void = { answer in
            guard answer == .OK, let u = p.url else { return }
            do { try Format.csv(r.columns, r.rows, titles: titles).write(to: u, options: .atomic) }
            catch { Task { await Dialogs.info("Não foi possível exportar", error.localizedDescription) } }
        }
        if let w = NSApp.mainWindow, w.attachedSheet == nil { p.beginSheetModal(for: w, completionHandler: write) } else { write(p.runModal()) }
    }
}

extension AppData { var env: Env? { envs.first { $0.id == activeEnv } } }
