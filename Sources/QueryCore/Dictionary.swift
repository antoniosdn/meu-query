import Foundation

/// Dicionário do Protheus lido direto do banco: tabelas (SX2) e o desenho do código da filial.
struct ProtheusDictionary: Sendable {
    struct Table: Sendable { let info: TableInfo, modes: (company: String, unit: String, branch: String) }
    let tables: [String: Table], ordered: [TableInfo]
    /// Uma letra por posição da filial: E (empresa), U (unidade) e F (filial). Exemplo: EEUUFF.
    let layout: String
    let branches: Set<String>

    /// Mesmo resultado da função xFilial: em branco nas partes que a tabela compartilha.
    func xFilial(_ alias: String, branch: String) -> String? {
        guard let m = tables[alias]?.modes else { return nil }
        let l = Array(layout.count == branch.count ? layout : String(repeating: "F", count: branch.count))
        return String(zip(l, branch).map { part, c in (part == "E" ? m.company : part == "U" ? m.unit : m.branch) == "C" ? " " : c })
    }
}

/// Guarda o dicionário em memória por alguns minutos: a lista de tabelas é a mesma a cada consulta.
public actor DictionaryCache {
    struct Key: Hashable { let kind: ConnectionKind, host, port, database, user, company, branch: String }
    private var kept: [Key: (date: Date, value: ProtheusDictionary?)] = [:]
    public init() {}
    func get(_ k: Key) -> ProtheusDictionary?? { kept[k].flatMap { $0.date.timeIntervalSinceNow > -600 ? .some($0.value) : nil } }
    func set(_ k: Key, _ v: ProtheusDictionary?) { kept[k] = (Date(), v) }
    func forget(_ k: Key) { kept[k] = nil }
}

public enum Macros {
    /// Troca as macros do Protheus e confere se é uma consulta só, como faz o fonte TLPP.
    static func translate(_ sql: String, table: (String) throws -> String, branch: (String) throws -> String) throws -> String {
        let ns = sql as NSString, t = SQLText.tokens(sql)
        var out = "", at = 0, ended = false
        for (i, k) in t.enumerated() {
            if ended, k.kind != .comment { throw QueryError("Envie uma instrução por vez: há texto depois do ponto e vírgula.") }
            out += ns.substring(with: NSRange(location: at, length: k.range.location - at)); at = NSMaxRange(k.range)
            if k.kind == .symbol, k.text == ";" { ended = true; continue }
            if k.kind == .symbol, k.text == "%", i + 2 < t.count, t[i + 1].text.lowercased() == "exp", t[i + 2].text == ":" { throw QueryError("A macro %exp:% não funciona aqui. Escreva o valor na consulta.") }
            guard k.kind == .macro else { out += k.text; continue }
            let m = k.text.dropFirst().dropLast(), name = m.split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespaces).uppercased() } ?? ""
            if m.lowercased() == "notdel" { out += "D_E_L_E_T_ = ' '" }
            else if m.lowercased().hasPrefix("table:") { out += try table(name) }
            else { out += "'" + (try branch(name)) + "'" }
        }
        out = (out + ns.substring(from: at)).trimmingCharacters(in: .whitespacesAndNewlines)
        let first = t.first { $0.kind != .comment && $0.text != "(" }?.text.uppercased() ?? ""
        guard ["SELECT", "WITH"].contains(first) else { throw QueryError("Esta versão aceita só SELECT e WITH.") }
        return out
    }
    private static let writes: Set<String> = Set("INTO INSERT UPDATE DELETE MERGE EXEC EXECUTE CREATE ALTER DROP TRUNCATE GRANT REVOKE DENY COMMIT ROLLBACK SAVE SHUTDOWN KILL BACKUP RESTORE DBCC USE SET DECLARE RECONFIGURE WAITFOR OPENROWSET OPENQUERY OPENDATASOURCE".split(separator: " ").map(String.init))
    /// O SQL Server não tem transação só de leitura; aqui se recusa o que grava. Nome entre aspas ou colchetes passa.
    static func refuseWrites(_ sql: String) throws {
        let t = SQLText.tokens(sql).filter { $0.kind != .comment }
        for (i, k) in t.enumerated() where k.kind == .word && writes.contains(k.text.uppercased()) && (i == 0 || !["[", "."].contains(t[i - 1].text)) {
            throw QueryError("A consulta usa \(k.text.uppercased()), e o Meu Query só lê dados. Se for nome de coluna, escreva entre colchetes: [\(k.text)].")
        }
    }
}
