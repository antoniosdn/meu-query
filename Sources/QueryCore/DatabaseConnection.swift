import Foundation

/// Conversa direto com o banco do Protheus. Abre uma conexão por pedido e fecha no fim.
public struct DatabaseConnection: Connection {
    let env: Env, cache: DictionaryCache
    public init(env: Env, cache: DictionaryCache) { self.env = env; self.cache = cache }

    private var company: String { env.company.trimmingCharacters(in: .whitespaces) }
    private var branch: String { env.branch.trimmingCharacters(in: .whitespaces) }

    /// Banco aberto, com a mesma forma de leitura nos dois.
    private struct Session {
        let postgres: Postgres?, server: SQLServer?
        /// Leitura interna, de SQL escrito aqui.
        func read(_ sql: String) throws -> RawResult { try postgres?.run(sql) ?? server!.run(sql) }
        func query(_ sql: String, limit: Int, skip: Int) throws -> RawResult {
            if let postgres {
                // O cursor só aceita leitura, e a transação READ ONLY garante o resto.
                try postgres.run("BEGIN READ ONLY"); try postgres.run("DECLARE meuquery NO SCROLL CURSOR FOR " + sql)
                if skip > 0 { try postgres.run("MOVE FORWARD \(skip) FROM meuquery") }
                return try postgres.run("FETCH FORWARD \(limit + 1) FROM meuquery")
            }
            try Macros.refuseWrites(sql)
            // Sem bloqueio de leitura, para não segurar quem está usando o Protheus. O SQL fica na primeira linha, para o número da linha no erro bater.
            var r = try server!.run("SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED; SET ROWCOUNT \(skip + limit + 1); BEGIN TRANSACTION; " + sql + "\n; ROLLBACK; SET ROWCOUNT 0")
            r.rows.removeFirst(min(skip, r.rows.count))
            return r
        }
    }

    private func with<T: Sendable>(_ work: @escaping @Sendable (Session) throws -> T) async throws -> T {
        let flag = CancelFlag(), env = env
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                DispatchQueue.global(qos: .userInitiated).async { c.resume(with: Result { try Self.open(env, flag, work) }) }
            }
        } onCancel: { flag.set() }
    }
    private static func open<T>(_ env: Env, _ flag: CancelFlag, _ work: (Session) throws -> T) throws -> T {
        let (host, instance, port) = try env.server()
        guard !env.database.trimmingCharacters(in: .whitespaces).isEmpty else { throw QueryError("Preencha o nome do banco do ambiente “\(env.name)”.") }
        guard !env.user.isEmpty else { throw QueryError("Preencha o usuário do ambiente “\(env.name)”.") }
        let database = env.database.trimmingCharacters(in: .whitespaces)
        do {
            if env.kind == .postgres {
                let p = try Postgres(host: host, port: port ?? 5432, database: database, user: env.user, password: env.password, allowInvalidCert: env.allowInvalidCert, cancel: flag)
                defer { p.close() }
                do { return try work(Session(postgres: p, server: nil)) } catch is CancellationError { p.stop(); throw CancellationError() }
            }
            let s = try SQLServer(host: host, port: try port ?? instance.map { try SQLServer.port(host: host, instance: $0) } ?? 1433, database: database, user: env.user, password: env.password, allowInvalidCert: env.allowInvalidCert, cancel: flag)
            defer { s.close() }
            return try work(Session(postgres: nil, server: s))
        } catch let e as DatabaseError {
            switch e.code {
            case "28P01", "28000", "18456": throw QueryError("O banco recusou o usuário ou a senha do ambiente “\(env.name)”.", detail: e.message + "\n" + e.detail)
            case "3D000", "4060": throw QueryError("O banco “\(database)” não existe ou o usuário não tem acesso a ele.", detail: e.message + "\n" + e.detail)
            default: throw QueryError(e.message, detail: e.detail)
            }
        }
    }

    // MARK: Dicionário

    private var key: DictionaryCache.Key { .init(kind: env.kind, host: env.host, port: env.port, database: env.database, user: env.user, company: company, branch: branch) }
    private static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }
    private static func str(_ c: Cell) -> String { switch c { case .text(let s): s.trimmingCharacters(in: .whitespaces); case .number(let n): String(Int(n)); case .bool(let b): b ? "T" : "F" } }
    private static func int(_ c: Cell) -> Int { if case .number(let n) = c { Int(n) } else { Int(str(c)) ?? 0 } }
    /// Nome da tabela do dicionário para a empresa. Exemplo: SX2010.
    private func sx(_ t: String) throws -> String {
        guard !company.isEmpty else { throw QueryError("Preencha a empresa do ambiente “\(env.name)”: é ela que define as tabelas.") }
        guard company.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { throw QueryError("Código de empresa inválido no ambiente “\(env.name)”.") }
        return t + company.uppercased() + "0"
    }
    /// Nulo quando o dicionário não está no banco (ambiente antigo, com SX em arquivo).
    private func dictionary() async throws -> ProtheusDictionary? {
        if let d = await cache.get(key) { return d }
        let sx2 = try sx("SX2"), company = company, branch = branch
        let d: ProtheusDictionary? = try await with { s in
            let r: RawResult
            do { r = try s.read("SELECT X2_CHAVE, X2_ARQUIVO, X2_NOME, X2_MODOEMP, X2_MODOUN, X2_MODO FROM \(sx2) WHERE D_E_L_E_T_ = ' ' ORDER BY X2_CHAVE") }
            catch let e as DatabaseError where ["42P01", "208"].contains(e.code) { return nil }
            var tables: [String: ProtheusDictionary.Table] = [:], ordered: [TableInfo] = []
            for x in r.rows.map({ $0.map(Self.str) }) where !x[0].isEmpty {
                let i = TableInfo(alias: x[0], name: x[1].isEmpty ? x[0] + company + "0" : x[1], title: x[2])
                tables[x[0]] = .init(info: i, modes: (x[3], x[4], x[5])); ordered.append(i)
            }
            var layout = "", branches: Set<String> = []
            do {
                for x in try s.read("SELECT M0_CODFIL, M0_LEIAUTE FROM SYS_COMPANY WHERE M0_CODIGO = \(Self.quote(company)) AND D_E_L_E_T_ = ' '").rows.map({ $0.map(Self.str) }) {
                    branches.insert(x[0]); if layout.isEmpty || x[0] == branch { layout = x[1] }
                }
            } catch let e as DatabaseError where ["42P01", "208", "42703", "207"].contains(e.code) {}
            return ProtheusDictionary(tables: tables, ordered: ordered, layout: layout, branches: branches)
        }
        await cache.set(key, d)
        return d
    }
    private func required() async throws -> ProtheusDictionary {
        guard let d = try await dictionary() else { throw QueryError("O dicionário da empresa \(company) não está neste banco (tabela \(try sx("SX2"))). Confira a empresa e o nome do banco. Sem ele, a consulta funciona só com o nome físico das tabelas, sem %table% e %xfilial%.") }
        return d
    }

    func everyTable() async throws -> [TableInfo] { try await required().ordered }

    // MARK: Conexão

    public func execute(_ sql: String, limit: Int, skip: Int) async throws -> ResultPage {
        // O dicionário só é lido antes quando há macro que depende dele.
        let needs = SQLText.tokens(sql).contains { $0.kind == .macro && $0.text.lowercased() != "%notdel%" }
        let d = needs ? try await required() : nil, branch = branch
        func missing(_ a: String) -> QueryError { QueryError("Tabela \(a) não encontrada no dicionário.") }
        let real = try Macros.translate(sql, table: { a in guard let t = d?.tables[a] else { throw missing(a) }; return t.info.name },
                                        branch: { a in
                                            guard !branch.isEmpty else { throw QueryError("Preencha a filial do ambiente “\(env.name)” para usar %xfilial%.") }
                                            guard let x = d?.xFilial(a, branch: branch) else { throw missing(a) }; return x })
        let sx3 = company.isEmpty ? nil : try sx("SX3")
        do {
            return try await with { s in
                let start = Date()
                var r = try s.query(real, limit: limit, skip: skip)
                let more = r.rows.count > limit, ms = Int(Date().timeIntervalSince(start) * 1000)
                if more { r.rows.removeLast(r.rows.count - limit) }
                if let sx3 { try Self.describe(&r, sx3, s) }
                return ResultPage(columns: r.columns, rows: r.rows, hasMore: more, ms: ms, executedSQL: real)
            }
        } catch let e as QueryError { throw QueryError(e.message, detail: [e.detail, "SQL enviado ao banco:\n" + real].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")) }
    }
    /// Completa título, tipo e tamanho das colunas que são campos do SX3.
    private static func describe(_ r: inout RawResult, _ sx3: String, _ s: Session) throws {
        let names = Set(r.columns.map(\.name).filter { n in n.count <= 10 && n.contains("_") && n.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } })
        guard !names.isEmpty else { return }
        // O nome vai também completado com espaços: em coluna de tamanho variável o PostgreSQL diferencia.
        let list = names.sorted().flatMap { n in Set([n, n.padding(toLength: 10, withPad: " ", startingAt: 0)]).sorted() }.map(quote).joined(separator: ",")
        let found: RawResult
        do { found = try s.read("SELECT X3_CAMPO, X3_TITULO, X3_TIPO, X3_TAMANHO, X3_DECIMAL FROM \(sx3) WHERE X3_CAMPO IN (\(list)) AND D_E_L_E_T_ = ' '") }
        catch is DatabaseError { return }
        let fields = Dictionary(found.rows.map { (str($0[0]), $0) }, uniquingKeysWith: { a, _ in a })
        for i in r.columns.indices {
            guard let f = fields[r.columns[i].name] else { continue }
            let base = r.columns[i].type, type = str(f[2]), size = r.columns[i].size
            // Um apelido pode ter nome de campo e outro conteúdo; só vale se o tipo combinar.
            guard type == base || base == "C" && (type == "M" || type == "D" && size == 8 || type == "L" && size == 1) else { continue }
            r.columns[i].type = type; r.columns[i].size = int(f[3]); r.columns[i].decimals = int(f[4])
            let t = str(f[1]); if !t.isEmpty { r.columns[i].title = t }
            if type == "L", base == "C" { for k in r.rows.indices { r.rows[k][i] = .bool(r.rows[k][i] == .text("T")) } }
        }
    }
    public func tables(_ search: String) async throws -> (items: [TableInfo], hasMore: Bool) {
        func plain(_ s: String) -> String { s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil) }
        let q = plain(search.trimmingCharacters(in: .whitespaces)), all = try await required().ordered
        let hit = q.isEmpty ? all : all.filter { plain("\($0.alias)|\($0.name)|\($0.title)").contains(q) }
        return (Array(hit.prefix(500)), hit.count > 500)
    }
    public func structure(_ alias: String) async throws -> TableStructure {
        let a = alias.trimmingCharacters(in: .whitespaces).uppercased()
        guard let t = try await required().tables[a]?.info else { throw QueryError("Tabela \(a) não encontrada no dicionário.") }
        let sx3 = try sx("SX3"), six = try sx("SIX")
        return try await with { s in
            let f = try s.read("SELECT X3_CAMPO, X3_TITULO, X3_DESCRIC, X3_TIPO, X3_TAMANHO, X3_DECIMAL, X3_CONTEXT FROM \(sx3) WHERE X3_ARQUIVO = \(Self.quote(a)) AND D_E_L_E_T_ = ' ' ORDER BY X3_ORDEM").rows
            let i = try s.read("SELECT ORDEM, CHAVE, DESCRICAO FROM \(six) WHERE INDICE = \(Self.quote(a)) AND D_E_L_E_T_ = ' ' ORDER BY ORDEM").rows
            return TableStructure(alias: a, name: t.name, title: t.title,
                fields: f.map { FieldInfo(name: Self.str($0[0]), title: Self.str($0[1]), description: Self.str($0[2]), type: Self.str($0[3]), size: Self.int($0[4]), decimals: Self.int($0[5]), virtual: Self.str($0[6]) == "V") },
                indexes: i.map { IndexInfo(order: Self.str($0[0]), key: Self.str($0[1]), description: Self.str($0[2])) })
        }
    }
    public func info() async throws -> ServerInfo {
        await cache.forget(key)
        let d = company.isEmpty ? nil : try await dictionary(), postgres = env.kind == .postgres
        if let d, !branch.isEmpty, !d.branches.isEmpty, !d.branches.contains(branch) { throw QueryError("O banco respondeu, mas a filial \(branch) não existe na empresa \(company).") }
        let v = try await with { s in
            postgres ? "PostgreSQL " + (s.postgres?.version.split(separator: " ").first.map(String.init) ?? "") : try s.read("SELECT @@VERSION").rows.first.map { Self.str($0[0]) } ?? ""
        }
        let short = v.replacingOccurrences(of: "Microsoft ", with: "").components(separatedBy: " (").first ?? v
        return ServerInfo(version: d.map { "\($0.ordered.count) tabelas no dicionário" } ?? "sem dicionário do Protheus neste banco", database: short, company: company, branch: branch)
    }
}
