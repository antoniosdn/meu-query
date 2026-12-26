import CommonCrypto
import CryptoKit
import Foundation

/// Cliente do protocolo 3 do PostgreSQL, só com o que uma consulta precisa.
final class Postgres {
    private let wire: Wire
    private var key: [UInt8]?
    private let host: String, port: Int
    private(set) var version = ""

    init(host: String, port: Int, database: String, user: String, password: String, allowInvalidCert: Bool, cancel: CancelFlag) throws {
        self.host = host; self.port = port
        wire = try Wire(host: host, port: port, cancel: cancel)
        try wire.write(Self.int(8) + Self.int(80877103))
        let encrypted = try wire.read(1) == [UInt8(ascii: "S")]
        if encrypted { try wire.startTLS(allowInvalidCert: allowInvalidCert) }
        var p = Self.int(196608)
        for (k, v) in [("user", user), ("database", database), ("client_encoding", "UTF8"), ("DateStyle", "ISO"), ("application_name", "Meu Query")] { p += Self.str(k) + Self.str(v) }
        p.append(0)
        try wire.write(Self.int(p.count + 4) + p)
        try login(user, password, encrypted)
    }
    func close() { wire.close() }
    /// Pede ao servidor para interromper a consulta: só fechar a conexão a deixaria rodando.
    func stop() {
        guard let key, let w = try? Wire(host: host, port: port, cancel: CancelFlag(), timeout: 5) else { return }
        try? w.write(Self.int(16) + Self.int(80877102) + key); _ = try? w.read(1)
    }

    private static func int(_ n: Int) -> [UInt8] { withUnsafeBytes(of: UInt32(truncatingIfNeeded: n).bigEndian, Array.init) }
    private static func str(_ s: String) -> [UInt8] { Array(s.utf8) + [0] }
    private static func int(_ b: some Collection<UInt8>) -> Int { b.reduce(0) { $0 << 8 | Int($1) } }
    private func send(_ t: Character, _ body: [UInt8]) -> [UInt8] { [t.asciiValue!] + Self.int(body.count + 4) + body }
    private func next() throws -> (Character, [UInt8]) {
        let h = try wire.read(5)
        return (Character(UnicodeScalar(h[0])), try wire.read(Self.int(h[1...]) - 4))
    }

    private func login(_ user: String, _ password: String, _ encrypted: Bool) throws {
        var scram: (first: String, nonce: String)?, signature = Data()
        while true {
            let (t, b) = try next()
            switch t {
            case "E": throw Self.error(b)
            case "K": key = b
            case "S": let p = b.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }; if p.count == 2, p[0] == "server_version" { version = p[1] }
            case "Z": return
            case "R":
                let data = Array(b[4...])
                switch Self.int(b[0..<4]) {
                case 0: break
                case 3:
                    guard encrypted else { throw QueryError("O servidor pediu a senha sem criptografia. O Meu Query não envia: ligue o SSL no PostgreSQL ou use scram-sha-256.") }
                    try wire.write(send("p", Self.str(password)))
                case 5:
                    func md5(_ d: Data) -> String { Insecure.MD5.hash(data: d).map { String(format: "%02x", $0) }.joined() }
                    try wire.write(send("p", Self.str("md5" + md5(Data(md5(Data((password + user).utf8)).utf8) + data))))
                case 10:
                    guard data.split(separator: 0).contains(where: { $0.elementsEqual("SCRAM-SHA-256".utf8) }) else { throw QueryError("O servidor pede uma forma de login que o Meu Query não conhece.") }
                    let nonce = Data((0..<18).map { _ in UInt8.random(in: 0...255) }).base64EncodedString(), first = "n=,r=" + nonce
                    scram = (first, nonce)
                    try wire.write(send("p", Self.str("SCRAM-SHA-256") + Self.int(first.utf8.count + 3) + Array(("n,," + first).utf8)))
                case 11:
                    let server = String(decoding: data, as: UTF8.self)
                    var f: [Character: String] = [:]
                    for x in server.split(separator: ",") where x.count > 2 { f[x.first!] = String(x.dropFirst(2)) }
                    guard let scram, let r = f["r"], r.hasPrefix(scram.nonce), let salt = f["s"].flatMap({ Data(base64Encoded: $0) }), let n = f["i"].flatMap(UInt32.init), n > 0 else { throw QueryError("O login com o PostgreSQL falhou: resposta inesperada.") }
                    let pass = Array(password.precomposedStringWithCompatibilityMapping.utf8).map { CChar(bitPattern: $0) }
                    var salted = [UInt8](repeating: 0, count: 32)
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pass, pass.count, Array(salt), salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), n, &salted, 32)
                    func mac(_ k: some ContiguousBytes, _ s: String) -> Data { Data(HMAC<SHA256>.authenticationCode(for: Data(s.utf8), using: SymmetricKey(data: k))) }
                    let client = mac(salted, "Client Key"), bare = "c=biws,r=" + r, auth = scram.first + "," + server + "," + bare
                    let sign = mac(Data(SHA256.hash(data: client)), auth)
                    signature = mac(mac(salted, "Server Key"), auth)
                    try wire.write(send("p", Array((bare + ",p=" + Data(zip(client, sign).map { $0 ^ $1 }).base64EncodedString()).utf8)))
                case 12:
                    guard String(decoding: data, as: UTF8.self).hasPrefix("v=" + signature.base64EncodedString()) else { throw QueryError("O servidor não provou que conhece a senha. A conexão foi recusada por segurança.") }
                default: throw QueryError("O servidor pede uma forma de login que o Meu Query não conhece.")
                }
            default: break
            }
        }
    }

    /// Executa um comando só: o protocolo estendido recusa mais de um.
    @discardableResult func run(_ sql: String) throws -> RawResult {
        try wire.write(send("P", [0] + Self.str(sql) + [0, 0]) + send("B", [0, 0, 0, 0, 0, 0, 0, 0]) + send("D", [UInt8(ascii: "P"), 0]) + send("E", [0, 0, 0, 0, 0]) + send("S", []))
        var out = RawResult(), types: [Int] = [], failed: DatabaseError?
        while true {
            let (t, b) = try next()
            switch t {
            case "T":
                var i = 2
                for _ in 0..<Self.int(b[0..<2]) {
                    let e = b[i...].firstIndex(of: 0)!, name = String(decoding: b[i..<e], as: UTF8.self)
                    let oid = Self.int(b[(e + 7)..<(e + 11)]), mod = Int(Int32(truncatingIfNeeded: Self.int(b[(e + 13)..<(e + 17)])))
                    i = e + 19; types.append(oid); out.columns.append(Self.column(name, oid, mod))
                }
            case "D":
                var i = 2, row: [Cell] = []; row.reserveCapacity(types.count)
                for t in types {
                    let n = Self.int(b[i..<(i + 4)]); i += 4
                    if n == 0xFFFF_FFFF { row.append(.text("")); continue }
                    row.append(Self.cell(b[i..<(i + n)], t)); i += n
                }
                out.rows.append(row)
            case "E": failed = Self.error(b)
            case "Z": if let failed { throw failed }; return out
            default: break
            }
        }
    }
    private static func column(_ name: String, _ oid: Int, _ mod: Int) -> Column {
        let n = name.uppercased()
        switch oid {
        case 16: return Column(name: n, title: n, type: "L", size: 1)
        case 20, 21, 23, 26, 700, 701: return Column(name: n, title: n, type: "N", size: 15)
        case 1700: return Column(name: n, title: n, type: "N", size: mod > 4 ? (mod - 4) >> 16 & 0xFFFF : 15, decimals: mod > 4 ? (mod - 4) & 0x7FF : 0)
        case 17: return Column(name: n, title: n, type: "M", size: 10)
        default: return Column(name: n, title: n, type: "C", size: [1042, 1043].contains(oid) && mod > 4 ? mod - 4 : 0)
        }
    }
    private static func cell(_ b: ArraySlice<UInt8>, _ oid: Int) -> Cell {
        // Banco SQL_ASCII devolve os bytes como foram gravados.
        let s = String(bytes: b, encoding: .utf8) ?? Decode.cp1252(b)
        switch oid {
        case 16: return .bool(s == "t")
        case 700, 701: return Double(s).map(Cell.number) ?? .text(s)
        case 20, 21, 23, 26, 1700: return Decode.number(s)
        case 17:
            guard s.hasPrefix("\\x") else { return .text(s) }
            func hex(_ c: UInt8) -> UInt8 { c < 58 ? c - 48 : c - 87 }
            let h = Array(b.dropFirst(2))
            return Decode.binary(stride(from: 0, to: h.count - 1, by: 2).map { hex(h[$0]) << 4 | hex(h[$0 + 1]) })
        default: return Decode.text(s)
        }
    }
    private static func error(_ b: [UInt8]) -> DatabaseError {
        var f: [Character: String] = [:]
        for p in b.split(separator: 0) { f[Character(UnicodeScalar(p.first!))] = String(bytes: p.dropFirst(), encoding: .utf8) ?? Decode.cp1252(p.dropFirst()) }
        return DatabaseError(code: f["C"] ?? "", message: f["M"] ?? "Erro no PostgreSQL.", detail: [f["D"], f["H"], f["C"].map { "Código \($0)" }].compactMap { $0 }.joined(separator: "\n"))
    }
}
