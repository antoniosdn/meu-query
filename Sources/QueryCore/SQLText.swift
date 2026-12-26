import Foundation

/// Leitura leve do SQL, só para cores, escolha do comando e avisos. Quem interpreta de verdade é o banco.
public enum SQLText {
    public enum Kind: Sendable { case keyword, string, number, comment, macro, word, symbol }
    public struct Token: Sendable { public let range: NSRange; public let kind: Kind; public let text: String }

    static let keywords: Set<String> = Set("""
    SELECT FROM WHERE AND OR NOT IN IS NULL LIKE BETWEEN EXISTS AS ON JOIN INNER LEFT RIGHT FULL OUTER CROSS UNION ALL DISTINCT GROUP BY HAVING ORDER ASC DESC
    CASE WHEN THEN ELSE END WITH TOP LIMIT OFFSET FETCH NEXT ROWS ROW ONLY OVER PARTITION COUNT SUM MIN MAX AVG CAST CONVERT COALESCE ISNULL NVL SUBSTRING SUBSTR
    TRIM LTRIM RTRIM UPPER LOWER LENGTH LEN ROUND ABS EXCEPT INTERSECT LATERAL USING VALUES
    """.split(whereSeparator: \.isWhitespace).map(String.init))

    public static func tokens(_ s: String) -> [Token] {
        let u = Array(s.utf16), n = u.count; var out: [Token] = [], i = 0
        func ch(_ k: Int) -> UInt16 { k < n ? u[k] : 0 }
        func word(_ c: UInt16) -> Bool { (65...90).contains(c) || (97...122).contains(c) || (48...57).contains(c) || c == 95 || c > 127 }
        func add(_ a: Int, _ k: Kind) { out.append(Token(range: NSRange(location: a, length: i - a), kind: k, text: String(decoding: u[a..<i], as: UTF16.self))) }
        while i < n {
            let c = u[i], a = i
            if c == 32 || (9...13).contains(c) { i += 1 }
            else if c == 45, ch(i + 1) == 45 { while i < n, u[i] != 10 { i += 1 }; add(a, .comment) }
            else if c == 47, ch(i + 1) == 42 {
                i += 2; while i < n, !(u[i] == 42 && ch(i + 1) == 47) { i += 1 }
                i = min(i + 2, n); add(a, .comment)
            } else if c == 39 || c == 34 {
                i += 1
                while i < n { if u[i] == c { if ch(i + 1) == c { i += 2; continue }; break }; i += 1 }
                i = min(i + 1, n); add(a, c == 39 ? .string : .word)
            } else if c == 37, let e = macroEnd(u, i) { i = e; add(a, .macro) }
            else if (48...57).contains(c) { while i < n, (48...57).contains(u[i]) || u[i] == 46 { i += 1 }; add(a, .number) }
            else if word(c) {
                while i < n, word(u[i]) { i += 1 }
                let t = String(decoding: u[a..<i], as: UTF16.self).uppercased()
                add(a, keywords.contains(t) ? .keyword : .word)
            } else { i += 1; add(a, .symbol) }
        }
        return out
    }
    /// Fim de %table:XXX%, %xfilial:XXX% ou %notDel%, se houver um em `i`.
    private static func macroEnd(_ u: [UInt16], _ i: Int) -> Int? {
        var j = i + 1
        while j < u.count, j - i < 24, u[j] != 37, u[j] != 10 { j += 1 }
        guard j < u.count, u[j] == 37 else { return nil }
        let t = String(decoding: u[(i + 1)..<j], as: UTF16.self).lowercased()
        return t == "notdel" || t.hasPrefix("table:") || t.hasPrefix("xfilial:") ? j + 1 : nil
    }

    /// Trecho a executar: a seleção ou, sem ela, o comando onde está o cursor (separados por ponto e vírgula).
    public static func statement(_ s: String, selection: NSRange) -> String {
        let ns = s as NSString
        if selection.length > 0, NSMaxRange(selection) <= ns.length {
            let t = ns.substring(with: selection)
            if !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return t }
        }
        var parts: [NSRange] = [], start = 0
        for t in tokens(s) where t.kind == .symbol && t.text == ";" { parts.append(NSRange(location: start, length: t.range.location - start)); start = NSMaxRange(t.range) }
        parts.append(NSRange(location: start, length: ns.length - start))
        let full = parts.filter { p in tokens(ns.substring(with: p)).contains { $0.kind != .comment } }
        // Cursor logo depois do ponto e vírgula, na mesma linha, ainda pertence ao comando anterior.
        var pos = min(selection.location, ns.length)
        let line = ns.lineRange(for: NSRange(location: pos, length: 0)).location, before = ns.substring(with: NSRange(location: line, length: pos - line))
        if before.trimmingCharacters(in: .whitespaces).hasSuffix(";"), let i = before.lastIndex(of: ";") { pos = line + before[..<i].utf16.count }
        let hit = full.first { pos <= NSMaxRange($0) } ?? full.last
        return hit.map { ns.substring(with: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
    }

    /// Nomes das colunas pedidas no primeiro SELECT; nulo quando não dá para saber (asterisco ou WITH).
    public static func requestedColumns(_ s: String) -> [String]? {
        var t = tokens(s).filter { $0.kind != .comment }[...]
        guard t.first?.text.uppercased() == "SELECT" else { return nil }
        t = t.dropFirst()
        if ["DISTINCT", "ALL"].contains(t.first?.text.uppercased() ?? "") { t = t.dropFirst() }
        if t.first?.text.uppercased() == "TOP" { t = t.dropFirst(2) }
        var items: [[Token]] = [[]], depth = 0, cases = 0
        for k in t {
            let x = k.kind == .keyword ? k.text.uppercased() : k.text
            if x == "(" { depth += 1 } else if x == ")" { depth -= 1 }
            if k.kind == .keyword { if x == "CASE" { cases += 1 } else if x == "END" { cases -= 1 } }
            if depth == 0, cases == 0 {
                if x == "," { items.append([]); continue }
                if k.kind == .keyword, ["FROM", "UNION", "WHERE", "ORDER", "EXCEPT", "INTERSECT", "LIMIT"].contains(x) { break }
            }
            items[items.count - 1].append(k)
        }
        var names: [String] = []
        for i in items {
            guard let l = i.last else { return nil }
            // Asterisco de coluna, não o de multiplicação nem o de COUNT(*).
            if l.text == "*" { return nil }
            names.append(l.kind == .word ? l.text.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).uppercased() : "")
        }
        return names
    }
    /// Aviso quando o Protheus devolveu menos colunas do que a consulta pediu (memo, nome repetido, D_E_L_E_T_ sem apelido).
    public static func missingColumns(_ sql: String, received: [Column]) -> String? {
        guard let asked = requestedColumns(sql), asked.count > received.count else { return nil }
        var left = received.map { $0.name.uppercased() }, lost: [String] = []
        for a in asked where !a.isEmpty { if let i = left.firstIndex(of: a) { left.remove(at: i) } else { lost.append(a) } }
        let n = asked.count - received.count
        let which = lost.count == n ? ": " + lost.joined(separator: ", ") : ""
        return (n == 1 ? "1 coluna pedida não veio" : "\(n) colunas pedidas não vieram") + which + ". O Protheus omite campo memo, nome repetido e D_E_L_E_T_ sem apelido."
    }

    public static func select(_ t: TableStructure) -> String {
        let a = t.alias, branch = t.fields.first { $0.name.hasSuffix("_FILIAL") && !$0.virtual }?.name
        var s = "SELECT *\nFROM %table:\(a)% \(a)\nWHERE "
        if let branch { s += "\(a).\(branch) = %xfilial:\(a)%\n  AND " }
        s += "\(a).%notDel%"
        let names = Set(t.fields.map(\.name))
        let order = (t.indexes.first?.key ?? "").split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }.filter { names.contains($0) }
        if !order.isEmpty { s += "\nORDER BY " + order.map { "\(a).\($0)" }.joined(separator: ", ") }
        return s
    }
}
