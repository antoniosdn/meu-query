import Foundation

public enum Format {
    /// Valor como o banco entrega, para colar em outra consulta.
    public static func raw(_ c: Cell) -> String {
        switch c {
        case .text(let s): s
        case .number(let n): number(n, 99, ".")
        case .bool(let b): b ? "T" : "F"
        }
    }
    /// Valor para leitura: data com barras e decimal com vírgula.
    public static func shown(_ c: Cell, _ col: Column) -> String {
        switch c {
        case .text(let s):
            if col.type == "D", s.utf8.count == 8, s.utf8.allSatisfy({ (48...57).contains($0) }) { return "\(s.suffix(2))/\(s.dropFirst(4).prefix(2))/\(s.prefix(4))" }
            return s
        case .number(let n): return number(n, col.decimals, ",")
        case .bool(let b): return b ? ".T." : ".F."
        }
    }
    private static func number(_ n: Double, _ decimals: Int, _ sep: String) -> String {
        guard n.isFinite else { return "" }
        let s: String
        // Coluna calculada vem com 8 decimais declarados; nela vale o número como ele é.
        if (1...4).contains(decimals) { s = String(format: "%.\(decimals)f", n) }
        else if n == n.rounded(), abs(n) < 9e15 { s = String(Int64(n)) }
        else { s = NSDecimalNumber(string: "\(n)").stringValue }
        return sep == "." ? s : s.replacingOccurrences(of: ".", with: sep)
    }
    public static func less(_ a: Cell, _ b: Cell) -> Bool {
        switch (a, b) {
        case (.number(let x), .number(let y)): x < y
        case (.bool(let x), .bool(let y)): !x && y
        case (.text(let x), .text(let y)): x < y
        default: raw(a) < raw(b)
        }
    }
    static func header(_ c: Column, titles: Bool) -> String { titles && !c.title.isEmpty ? c.title : c.name }

    /// Linhas separadas por tabulação, prontas para colar numa planilha.
    public static func tsv(_ cols: [Column], _ rows: [[Cell]], header: Bool, titles: Bool) -> String {
        func clean(_ s: String) -> String { s.replacingOccurrences(of: "[\\t\\r\\n]+", with: " ", options: .regularExpression) }
        let h = header ? [cols.map { clean(Self.header($0, titles: titles)) }.joined(separator: "\t")] : []
        return (h + rows.map { r in zip(r, cols).map { clean(shown($0, $1)) }.joined(separator: "\t") }).joined(separator: "\n")
    }
    /// Ponto e vírgula e marca UTF-8: o Excel em português abre direto, com acentos.
    public static func csv(_ cols: [Column], _ rows: [[Cell]], titles: Bool) -> Data {
        func q(_ s: String) -> String { s.contains(where: { ";\"\n\r".contains($0) || $0 == "\r\n" }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s }
        var out = "\u{FEFF}" + cols.map { q(header($0, titles: titles)) }.joined(separator: ";") + "\r\n"
        for r in rows { out += zip(r, cols).map { q(shown($0, $1)) }.joined(separator: ";") + "\r\n" }
        return Data(out.utf8)
    }
}
