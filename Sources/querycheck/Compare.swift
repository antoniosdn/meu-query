import Foundation
@testable import QueryCore

/// Roda as mesmas consultas direto no banco e pelo REST e mostra as diferenças.
/// O arquivo é uma lista JSON com dois ambientes, nessa ordem, no formato do dados.json do app, com a senha.
func compare(_ path: String) async throws {
    let envs = try JSONDecoder().decode([Env].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    let bank = DatabaseConnection(env: envs[0], cache: DictionaryCache()), rest = RESTConnection(env: envs[1], tokens: ProtheusTokens())
    func time<T>(_ f: () async throws -> T) async throws -> (T, String) { let t = Date(); let r = try await f(); return (r, String(format: "%.2fs", Date().timeIntervalSince(t))) }
    print("banco:", try await time { try await bank.info() }, "\nrest: ", try await time { try await rest.info() })

    let (a, ta) = try await time { try await bank.tables("") }, (b, tb) = try await time { try await rest.tables("") }
    check("lista de tabelas (banco \(ta), rest \(tb))", a.items == b.items && a.hasMore == b.hasMore, "\(zip(a.items, b.items).first { $0 != $1 }.map { "\($0)" } ?? "")")
    for s in ["fornecedor", "município", "SE1"] { let x = try await bank.tables(s).items, y = try await rest.tables(s).items; check("busca \(s): \(x.count)", x == y, "rest \(y.count)") }

    // Filial de todas as tabelas, em lotes: compara o SQL depois das macros.
    let all = await bank.allAliases(), step = 250
    var wrong: [String] = []
    for i in stride(from: 0, to: all.count, by: step * 4) {
        let part = Array(all[i..<min(i + step, all.count)]), sql = "SELECT COUNT(*) AS N FROM %table:SE4% WHERE E4_CODIGO IN (" + part.map { "%xfilial:\($0)%" }.joined(separator: ",") + ")"
        let x = try await bank.execute(sql, limit: 1, skip: 0).executedSQL.components(separatedBy: ","), y = try await rest.execute(sql, limit: 1, skip: 0).executedSQL.components(separatedBy: ",")
        for (n, p) in zip(x, y).enumerated() where p.0 != p.1 { wrong.append("\(part[min(n, part.count - 1)]) \(p)") }
    }
    check("%xfilial% por amostra de 1 em cada 4 lotes, de \(all.count) tabelas", wrong.isEmpty, "\(wrong.prefix(8))")

    for t in ["SA2", "SE1", "SB1", "SF1", "CT2"] {
        let (x, tx) = try await time { try await bank.structure(t) }, (y, ty) = try await time { try await rest.structure(t) }
        check("estrutura \(t), \(x.fields.count) campos (banco \(tx), rest \(ty))", x.fields == y.fields && x.name == y.name && x.title == y.title, "\(y.fields.count) \(zip(x.fields, y.fields).first { $0 != $1 }.map { "\($0)" } ?? "") \(x.name) \(y.name)")
        check("índices \(t): \(x.indexes.count)", x.indexes == y.indexes, "\(y.indexes.count) \(zip(x.indexes, y.indexes).first { $0 != $1 }.map { "\($0)" } ?? "")")
    }
    // Em servidor de cliente, poucas linhas: CHECK_LINHAS=5.
    let page = Int(ProcessInfo.processInfo.environment["CHECK_LINHAS"] ?? "") ?? 200
    for (sql, skip) in [
        ("SELECT A2_COD, A2_LOJA, A2_NOME, A2_EST, A2_ULTCOM, A2_MCOMPRA, R_E_C_N_O_ FROM %table:SA2% WHERE A2_FILIAL = %xfilial:SA2% AND %notDel% ORDER BY R_E_C_N_O_", 0),
        ("SELECT A2_COD, A2_LOJA, A2_NOME, A2_EST, A2_ULTCOM, A2_MCOMPRA, R_E_C_N_O_ FROM %table:SA2% WHERE A2_FILIAL = %xfilial:SA2% AND %notDel% ORDER BY R_E_C_N_O_", 7),
        ("SELECT * FROM %table:SA2% WHERE %notDel% ORDER BY R_E_C_N_O_", 0),
        ("SELECT * FROM %table:SE4% WHERE %notDel% ORDER BY R_E_C_N_O_", 0),
        ("SELECT * FROM %table:SB1% WHERE %notDel% ORDER BY R_E_C_N_O_", 0),
        ("SELECT A2_EST, COUNT(*) AS QTD, SUM(A2_MCOMPRA) AS TOTAL, MAX(A2_ULTCOM) AS ULTIMA FROM %table:SA2% WHERE %notDel% GROUP BY A2_EST ORDER BY A2_EST", 0),
        ("WITH F AS (SELECT A2_COD, A2_LOJA, A2_COD_MUN, A2_EST FROM %table:SA2% WHERE %notDel%) SELECT F.A2_COD, F.A2_LOJA, CC2.CC2_MUN FROM F JOIN %table:CC2% CC2 ON CC2_FILIAL = %xfilial:CC2% AND CC2_EST = F.A2_EST AND CC2_CODMUN = F.A2_COD_MUN AND CC2.%notDel% ORDER BY F.A2_COD, F.A2_LOJA", 0),
    ] {
        let name = String(sql.prefix(50)) + (skip > 0 ? " a partir de \(skip)" : "")
        do {
            let (x, tx) = try await time { try await bank.execute(sql, limit: page, skip: skip) }, (y, ty) = try await time { try await rest.execute(sql, limit: page, skip: skip) }
            // O REST omite memo e D_E_L_E_T_: compara o que veio pelos dois.
            let names = x.columns.map(\.name), only = names.filter { n in !y.columns.contains { $0.name == n } }
            var diff: [String] = []
            for (j, c) in y.columns.enumerated() {
                guard let i = names.firstIndex(of: c.name) else { diff.append("falta \(c.name)"); continue }
                // Coluna calculada não tem tamanho definido: cada caminho informa o seu.
                let a = x.columns[i], differs = a.title == a.name ? a.title != c.title || a.type != c.type : a != c
                if differs, diff.count < 6 { diff.append("\(x.columns[i]) x \(c)") }
                for (p, q) in zip(x.rows, y.rows) where !same(p[i], q[j]) { diff.append("\(c.name): \(p[i]) x \(q[j])"); break }
            }
            check("\(name): \(x.rows.count) linhas, \(y.columns.count) colunas (banco \(tx), rest \(ty)) só no banco: \(only)", diff.isEmpty && x.rows.count == y.rows.count && x.hasMore == y.hasMore && x.executedSQL == y.executedSQL, "\(y.rows.count) linhas \(diff.prefix(6))")
        } catch { check(name, false, "\(error.localizedDescription) \((error as? QueryError)?.detail ?? "")") }
    }

    // Tipos de dado, com valor conhecido.
    let types: [(String, Cell)] = envs[0].kind == .postgres ? [
        ("CAST('Ação €' AS text)", .text("Ação €")), ("CAST('ab' AS char(5))", .text("ab")), ("CAST(-12.50 AS numeric(10,2))", .number(-12.5)), ("CAST(12345678901234567890 AS numeric)", .text("12345678901234567890")),
        ("CAST(0.1 AS double precision)", .number(0.1)), ("CAST(-7 AS bigint)", .number(-7)), ("true", .bool(true)), ("CAST('2026-12-25' AS date)", .text("2026-12-25")), ("CAST('2026-12-25 10:20:30.5' AS timestamp)", .text("2026-12-25 10:20:30.5")), ("CAST(NULL AS int)", .text("")), ("CAST('\\x41e7e36f00' AS bytea)", .text("Ação")),
    ] : [
        ("CAST('Ação €' AS varchar(20))", .text("Ação €")), ("CAST('ab' AS char(5))", .text("ab")), ("N'日本 Ação'", .text("日本 Ação")), ("CAST(REPLICATE(CAST('x' AS varchar(max)), 9000) AS varchar(max))", .text(String(repeating: "x", count: 9000))),
        ("CAST(-12.50 AS numeric(10,2))", .number(-12.5)), ("CAST(12345678901234567890 AS numeric(38,0))", .text("12345678901234567890")), ("CAST(0.05 AS decimal(5,2))", .number(0.05)), ("CAST(0.1 AS float)", .number(0.1)), ("CAST(1.5 AS real)", .number(1.5)),
        ("CAST(-7 AS bigint)", .number(-7)), ("CAST(-7 AS int)", .number(-7)), ("CAST(-7 AS smallint)", .number(-7)), ("CAST(200 AS tinyint)", .number(200)), ("CAST(1 AS bit)", .bool(true)), ("CAST(-1.5 AS money)", .number(-1.5)), ("CAST(2.25 AS smallmoney)", .number(2.25)),
        ("CAST('20261225 10:20:30.500' AS datetime)", .text("2026-12-25 10:20:30.500")), ("CAST('18501225' AS datetime)", .text("1850-12-25 00:00:00")), ("CAST('20261225 10:20' AS smalldatetime)", .text("2026-12-25 10:20:00")), ("CAST('20261225' AS date)", .text("2026-12-25")), ("CAST('10:20:30.25' AS time(2))", .text("10:20:30.25")),
        ("CAST('2026-12-25 10:20:30.1234567' AS datetime2)", .text("2026-12-25 10:20:30.1234567")), ("CAST('2026-12-25 23:20:30 -03:00' AS datetimeoffset(0))", .text("2026-12-25 23:20:30 -03:00")),
        ("CAST('8EB19E79-0FDF-46BC-9C65-B27ECFC554F7' AS uniqueidentifier)", .text("8EB19E79-0FDF-46BC-9C65-B27ECFC554F7")), ("CAST(0x41E7E36F00 AS varbinary(max))", .text("Ação")), ("CAST(0x0102 AS varbinary(9))", .text("0x0102")), ("CAST(0x41E7E36F AS image)", .text("Ação")), ("CAST('Ação' AS text)", .text("Ação")), ("CAST(N'Ação' AS ntext)", .text("Ação")),
        ("CAST('<a>1</a>' AS xml)", .text("<a>1</a>")), ("CAST(CAST(-7 AS int) AS sql_variant)", .number(-7)), ("CAST(CAST('ab' AS varchar(9)) AS sql_variant)", .text("ab")), ("CAST(NULL AS int)", .text("")), ("CAST(NULL AS varchar(max))", .text("")),
    ]
    let tr = try await bank.execute("SELECT " + types.enumerated().map { "\($1.0) AS T\($0)" }.joined(separator: ", "), limit: 5, skip: 0)
    let bad = zip(types, tr.rows[0]).filter { $0.0.1 != $0.1 }.map { "\($0.0.0) veio \($0.1)" }
    check("tipos de dado: \(types.count)", bad.isEmpty && tr.rows[0].count == types.count, "\(bad)")
    if envs[0].kind == .sqlServer {
        var c = envs[0]; c.allowInvalidCert = false
        await fails("certificado interno sem autorização", containing: "não é confiável") { _ = try await DatabaseConnection(env: c, cache: DictionaryCache()).info() }
    } else {
        await fails("gravação recusada pelo banco", containing: "data-modifying") { _ = try await bank.execute("WITH X AS (DELETE FROM %table:SE4% WHERE 1=0 RETURNING 1) SELECT * FROM X", limit: 1, skip: 0) }
    }
    await fails("erro do banco", containing: "NAO_EXISTE", ignoringCase: true) { _ = try await bank.execute("SELECT NAO_EXISTE FROM %table:SE4%", limit: 1, skip: 0) }
    await fails("tabela fora do dicionário", containing: "não encontrada") { _ = try await bank.execute("SELECT 1 FROM %table:QQQ%", limit: 1, skip: 0) }
    var e = envs[0]; e.password += "x"
    await fails("senha errada", containing: "recusou o usuário") { _ = try await DatabaseConnection(env: e, cache: DictionaryCache()).info() }
    e = envs[0]; e.database = "nao_existe_xyz"
    await fails("banco inexistente", containing: "não existe") { _ = try await DatabaseConnection(env: e, cache: DictionaryCache()).info() }
// Trabalho limitado: se o cancelamento falhar, a consulta acaba sozinha em segundos.
    let burn = envs[0].kind == .postgres ? "SELECT COUNT(*) AS N FROM (SELECT A.X2_CHAVE FROM %table:SE4% Z, SX2990 A, SX2990 B LIMIT 300000000) T" : "SELECT COUNT(*) AS N FROM (SELECT TOP 150000000 CHECKSUM(A.name, B.name) AS X FROM sys.all_columns A, sys.all_columns B ORDER BY A.column_id) T WHERE X <> 7"
    let heavy = Task { try await bank.execute(burn, limit: 1, skip: 0) }
    try await Task.sleep(for: .milliseconds(1500)); let t = Date(); heavy.cancel(); let r = await heavy.result
    if case .failure(let x) = r { check("cancelar", x is CancellationError && Date().timeIntervalSince(t) < 2, "\(x)") } else { check("cancelar", false, "terminou antes") }
}
/// O REST passa os números por ponto flutuante com menos casas.
private func same(_ a: Cell, _ b: Cell) -> Bool {
    if case .number(let x) = a, case .number(let y) = b { return x == y || abs(x - y) <= max(abs(x), 1) * 1e-9 }
    // Identificador único: a caixa das letras muda conforme o driver.
    if case .text(let x) = a, case .text(let y) = b, x.count == 36, UUID(uuidString: x) != nil { return x.uppercased() == y.uppercased() }
    return a == b
}
func fails(_ name: String, containing s: String, ignoringCase: Bool, _ f: () async throws -> Void) async {
    do { try await f(); check(name, false, "não deu erro") } catch { check(name, error.localizedDescription.lowercased().contains(s.lowercased()), error.localizedDescription) }
}
extension DatabaseConnection {
    func allAliases() async -> [String] { (try? await everyTable().map(\.alias)) ?? [] }
}
