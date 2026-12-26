import Foundation
@testable import QueryCore

var failures = 0
func check(_ name: String, _ ok: Bool, _ info: @autoclosure () -> String = "") {
    print(ok ? "ok    \(name)" : "FALHA \(name) \(info())"); if !ok { failures += 1 }
}
func fails(_ name: String, containing s: String, _ f: () async throws -> Void) async {
    do { try await f(); check(name, false, "não deu erro") } catch { check(name, error.localizedDescription.contains(s), error.localizedDescription) }
}
if CommandLine.arguments.count > 1 { try await compare(CommandLine.arguments[1]); print(failures == 0 ? "\nTudo certo." : "\n\(failures) diferença(s)."); exit(failures == 0 ? 0 : 1) }
let vars = ProcessInfo.processInfo.environment
let tokens = ProtheusTokens()
var env = Env(name: "Local"); env.baseUrl = "127.0.0.1:\(vars["CHECK_PORT"]!)/rest/"; env.user = "teste"; env.password = "s3nhaç"; env.company = "99"; env.branch = " 01"
func con(_ e: Env) -> RESTConnection { RESTConnection(env: e, tokens: tokens) }
func with(_ f: (inout Env) -> Void) -> RESTConnection { var e = env; f(&e); return con(e) }

// Conexão
let i = try await con(env).info()
check("versão, empresa e filial", [i.version, i.database, i.company, i.branch] == ["1.0.0", "POSTGRES", "99", "01"], "\(i)")
let p1 = try await con(env).execute("SELECT 'ação' FROM X WHERE F=%xfilial:CC2%", limit: 500, skip: 0)
check("primeira página", p1.rows.count == 500 && p1.hasMore && p1.columns.count == 5)
check("SQL executado com acento", p1.executedSQL == "SELECT 'ação' FROM X WHERE F='01'", p1.executedSQL)
check("tipos dos valores", p1.rows[1] == [.number(2), .text("Ação"), .text(""), .number(2.5), .bool(true)], "\(p1.rows[1])")
check("número 1 não vira lógico", p1.rows[0][0] == .number(1))
let p3 = try await con(env).execute("SELECT 1", limit: 500, skip: 1000)
check("última página", p3.rows.count == 200 && !p3.hasMore && p3.rows[0][0] == .number(1001))
check("tabelas", try await con(env).tables("munic").items.map(\.name) == ["CC2990"])
let est = try await con(env).structure("CC2")
check("estrutura", est.fields.count == 4 && est.fields[3].virtual && est.indexes[0].key.hasPrefix("CC2_FILIAL"))
await fails("tabela fora do dicionário", containing: "Tabela QQQ não encontrada") { _ = try await con(env).structure("QQQ") }
do { _ = try await con(env).execute("SELECT NAO_EXISTE", limit: 1, skip: 0); check("erro do banco", false) }
catch let e as QueryError {
    check("erro do banco resumido", e.message == "column \"nao_existe\" does not exist;", e.message)
    check("erro do banco completo no detalhe", e.detail?.contains("Thread ID") == true && e.detail?.contains("SELECT NAO_EXISTE") == true)
}
await fails("senha errada", containing: "recusou o usuário") { _ = try await with { $0.password = "x" }.info() }
await fails("sem usuário", containing: "Preencha o usuário") { _ = try await with { $0.user = "" }.info() }
await fails("senha em branco chega ao servidor", containing: "recusou o usuário") { _ = try await with { $0.password = "" }.info() }
await fails("sem URL", containing: "Preencha a URL") { _ = try await with { $0.baseUrl = " " }.info() }
await fails("fonte não compilado", containing: "Compile o fonte") { _ = try await with { $0.baseUrl += "outro" }.info() }
await fails("REST ocupado", containing: "ocupado") { _ = try await con(env).execute("OCUPADO", limit: 1, skip: 0) }
await fails("servidor fora do ar", containing: "Não foi possível conectar") { _ = try await with { $0.baseUrl = "http://127.0.0.1:1/rest" }.info() }
let tk = with { $0.auth = .token }
check("token", try await tk.info().company == "99")
_ = try await tk.execute("DERRUBA", limit: 1, skip: 0)
check("token recusado é renovado", try await tk.info().company == "99")
await fails("token com usuário errado", containing: "não emitiu o token") { _ = try await with { $0.auth = .token; $0.user = "x" }.info() }
let slow = Task { try await con(env).execute("LENTO", limit: 1, skip: 0) }
try await Task.sleep(for: .milliseconds(300)); let t0 = Date(); slow.cancel(); _ = await slow.result
check("cancelar não espera o servidor", Date().timeIntervalSince(t0) < 1)

// Texto do SQL
func st(_ s: String, _ at: Int, _ len: Int = 0) -> String { SQLText.statement(s, selection: NSRange(location: at, length: len)) }
let two = "SELECT 1; -- a;b\nSELECT ';' AS X;\n"
check("comando do cursor: primeiro", st(two, 3) == "SELECT 1", st(two, 3))
check("cursor logo após o ponto e vírgula", st(two, 9) == "SELECT 1", st(two, 9))
check("comando do cursor: segundo", st(two, 25).hasSuffix("SELECT ';' AS X"), st(two, 25))
check("cursor no fim do texto", st(two, (two as NSString).length).hasSuffix("SELECT ';' AS X"))
check("seleção", st(two, 0, 8) == "SELECT 1")
check("seleção com emoji antes", st("-- 😀\nSELECT 2", 6, 8) == "SELECT 2", st("-- 😀\nSELECT 2", 6, 8))
check("texto vazio", st("  \n-- nada", 0) == "")
let k = SQLText.tokens("SELECT %table:SA1% /* x */ 'a''%notDel%' 7 % 4 -- fim").map(\.kind)
check("cores", k == [.keyword, .macro, .comment, .string, .number, .symbol, .number, .comment], "\(k)")
check("comentário e aspas abertos não travam", SQLText.tokens("SELECT 'abc").count == 2 && SQLText.tokens("/* a").count == 1)

// Colunas que não vieram
func miss(_ s: String, _ c: [String]) -> String? { SQLText.missingColumns(s, received: c.map { Column(name: $0, title: "", type: "C") }) }
check("coluna repetida", miss("SELECT A.X, B.X, Y FROM T", ["X", "Y"])?.contains("não veio: X.") == true, miss("SELECT A.X, B.X, Y FROM T", ["X", "Y"]) ?? "nulo")
check("memo", miss("select cv8_det, R_E_C_N_O_ from t", ["R_E_C_N_O_"])?.contains("CV8_DET") == true)
check("nada faltando", miss("SELECT DISTINCT A, COUNT(*) AS N, CASE WHEN A=1 THEN 2 END C, (SELECT MAX(Z) FROM K) M FROM T", ["A", "N", "C", "M"]) == nil)
check("asterisco não avisa", miss("SELECT A.*, B FROM T", ["B"]) == nil && miss("WITH X AS (SELECT 1) SELECT * FROM X", []) == nil)
check("vírgula dentro de função", miss("SELECT COALESCE(A,B), D FROM T", ["COALESCE", "D"]) == nil)
check("SELECT da tabela", SQLText.select(est) == "SELECT *\nFROM %table:CC2% CC2\nWHERE CC2.CC2_FILIAL = %xfilial:CC2%\n  AND CC2.%notDel%\nORDER BY CC2.CC2_FILIAL, CC2.CC2_EST, CC2.CC2_CODMUN", SQLText.select(est))

// Formatos
let cols = p1.columns, row: [Cell] = [.number(1234567.891), .text("a;\"b\"\nc"), .text("20261225"), .number(1500.5), .bool(false)]
check("leitura", zip(row, cols).map { Format.shown($0, $1) } == ["1234567,891", "a;\"b\"\nc", "25/12/2026", "1500,50", ".F."], "\(zip(row, cols).map { Format.shown($0, $1) })")
check("valor original", row.map(Format.raw)[2...] == ["20261225", "1500.5", "F"], "\(row.map(Format.raw))")
check("número inteiro grande", Format.raw(.number(123456789012)) == "123456789012" && Format.raw(.number(0.1)) == "0.1")
check("CSV", String(decoding: Format.csv(cols, [row], titles: true), as: UTF8.self) == "\u{FEFF}N;Descrição;Emissão;Valor;Ativo\r\n1234567,891;\"a;\"\"b\"\"\nc\";25/12/2026;1500,50;.F.\r\n")
check("copiar para planilha", Format.tsv(cols, [row], header: false, titles: true).components(separatedBy: "\t").count == 5)

// Conexão direta, sem banco
func macro(_ s: String) throws -> String { try Macros.translate(s, table: { $0 + "990" }, branch: { _ in "01" }) }
let translated = try macro("SELECT '%notDel%' -- %table:SA1%\nFROM %table:sa1% A WHERE F=%xfilial:SA1% AND A.%notDel% AND 7%2=1 ; ")
check("macros", translated == "SELECT '%notDel%' -- %table:SA1%\nFROM SA1990 A WHERE F='01' AND A.D_E_L_E_T_ = ' ' AND 7%2=1", translated)
await fails("duas instruções", containing: "uma instrução por vez") { _ = try macro("SELECT 1; SELECT 2") }
await fails("só leitura", containing: "só SELECT e WITH") { _ = try macro("-- x\nDELETE FROM A") }
await fails("macro exp", containing: "%exp:%") { _ = try macro("SELECT %exp:cVar% FROM A") }
for s in ["SELECT * INTO X FROM A", "WITH A AS (SELECT 1 B) DELETE FROM C", "SELECT 1 EXEC XP"] { await fails("recusa gravação: \(s)", containing: "só lê dados") { try Macros.refuseWrites(s) } }
try Macros.refuseWrites("SELECT [SET], A.USE, 'DELETE' AS X, D_E_L_E_T_, REPLACE(A,'1','2') FROM A -- UPDATE"); check("leitura passa", true)
func table(_ e: String, _ u: String, _ f: String) -> ProtheusDictionary.Table { .init(info: TableInfo(alias: "", name: "", title: ""), modes: (e, u, f)) }
let dic = ProtheusDictionary(tables: ["AAA": table("E", "E", "E"), "BBB": table("E", "C", "C"), "CCC": table("C", "C", "C"), "DDD": table("E", "E", "C")], ordered: [], layout: "EEUUFF", branches: [])
check("xFilial", ["AAA", "BBB", "CCC", "DDD", "ZZZ"].map { dic.xFilial($0, branch: "120101") } == ["120101", "12    ", "      ", "1201  ", nil])
var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(env)) as! [String: Any]
for k in ["kind", "host", "port", "database"] { old[k] = nil }
check("ambiente de versão anterior", try JSONDecoder().decode(Env.self, from: JSONSerialization.data(withJSONObject: old)) == env)
func server(_ h: String, _ p: String = "") throws -> String { var e = env; e.host = h; e.port = p; let s = try e.server(); return "\(s.host)|\(s.instance ?? "")|\(s.port ?? 0)" }
check("endereço do banco", try [server("srv"), server("srv\\TST"), server("srv,1435"), server("srv\\TST", "1435")] == ["srv||0", "srv|TST|0", "srv||1435", "srv|TST|1435"])
await fails("porta inválida", containing: "Porta inválida") { _ = try server("srv", "x") }
check("datas do SQL Server", [0, 693595, 738276, 3652058].map(SQLServer.date) == ["0001-01-01", "1900-01-01", "2022-05-02", "9999-12-31"], "\([0, 693595, 738276, 3652058].map(SQLServer.date))")
check("memo e binário", Decode.binary([0x41, 0xE7, 0xE3, 0x6F, 0]) == .text("Ação".replacingOccurrences(of: "ç", with: "ç")) && Decode.binary([1, 2]) == .text("0x0102"))
check("número longo não perde dígito", Decode.number("12345678901234567890") == .text("12345678901234567890") && Decode.number("-0.50") == .number(-0.5))
var direct = env; direct.kind = .postgres; direct.host = "127.0.0.1"; direct.port = "1"; direct.database = "x"
await fails("banco fora do ar", containing: "Sem resposta") { _ = try await DatabaseConnection(env: direct, cache: DictionaryCache()).info() }

// Gravação
let dir = URL(fileURLWithPath: vars["CHECK_DIR"]!).appendingPathComponent("dados")
var d = AppData(); d.envs = [env]; d.sheets = [Sheet(name: "Consulta 1", sql: "SELECT 1")]
let (clean, secrets) = d.split()
check("senha fora do arquivo", !String(decoding: try JSONEncoder().encode(clean), as: UTF8.self).contains("s3nha") && secrets.count == 1)
var back = clean; back.fill(secrets); check("senha volta ao carregar", back.envs == d.envs)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
try Data("{quebrado".utf8).write(to: dir.appendingPathComponent("dados.json"))
let (vazio, aviso) = Store(directory: dir, service: "local.meuquery.check").load()
check("arquivo ilegível é preservado e avisado", vazio.envs.isEmpty && aviso?.contains("cópia") == true)

print(failures == 0 ? "\nTudo certo." : "\n\(failures) falha(s)."); exit(failures == 0 ? 0 : 1)
