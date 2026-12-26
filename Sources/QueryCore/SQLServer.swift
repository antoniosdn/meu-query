import Foundation

/// Cliente do protocolo TDS 7.4 do SQL Server (2012 em diante), só com o que uma consulta precisa.
final class SQLServer {
    private let wire: Wire
    private var packet: [UInt8] = [], pos = 0, last = false

    init(host: String, port: Int, database: String, user: String, password: String, allowInvalidCert: Bool, cancel: CancelFlag) throws {
        wire = try Wire(host: host, port: port, cancel: cancel)
        // Pré-login: versão, criptografia ligada, instância, thread e MARS.
        let options: [(UInt8, [UInt8])] = [(0, [16, 0, 0, 0, 0, 0]), (1, [1]), (2, [0]), (3, [0, 0, 0, 0]), (4, [0])]
        var head: [UInt8] = [], body: [UInt8] = [], at = options.count * 5 + 1
        for (k, v) in options { head += [k, UInt8(at >> 8), UInt8(at & 255), 0, UInt8(v.count)]; body += v; at += v.count }
        try send(0x12, head + [0xFF] + body)
        let r = try message()
        var i = 0, mode: UInt8 = 2
        while i + 4 < r.count, r[i] != 0xFF { if r[i] == 1 { let o = Int(r[i + 1]) << 8 + Int(r[i + 2]); if o < r.count { mode = r[o] } }; i += 5 }
        guard mode == 1 || mode == 3 else { throw QueryError("Este SQL Server não aceita conexão criptografada, e o Meu Query não envia a senha aberta.") }
        try wire.startTLS(allowInvalidCert: allowInvalidCert, tds: true)
        try send(0x10, Self.login(host, database, user, password))
        _ = try result()
    }
    func close() { wire.close() }

    private static func le(_ n: Int, _ size: Int) -> [UInt8] { (0..<size).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) } }
    private static func ucs2(_ s: String) -> [UInt8] { s.utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] } }

    private static func login(_ host: String, _ database: String, _ user: String, _ password: String) -> [UInt8] {
        let hidden = ucs2(password).map { ($0 << 4 | $0 >> 4) ^ 0xA5 }
        // Estação, usuário, senha, aplicativo, servidor, extensão, biblioteca, idioma e banco.
        let fields = [ucs2("Mac"), ucs2(user), hidden, ucs2("Meu Query"), ucs2(host), [], ucs2("Meu Query"), [], ucs2(database)]
        var fixed: [UInt8] = le(0x74000004, 4) + le(4096, 4) + le(0, 4) + le(Int(getpid()), 4) + le(0, 4)
        fixed += [0xE0, 0x03, 0, 0] + le(0, 4) + le(0x0409, 4)
        var data: [UInt8] = [], at = 94
        for f in fields { fixed += le(at, 2) + le(f.count / 2, 2); data += f; at += f.count }
        fixed += [UInt8](repeating: 0, count: 6)
        for _ in 0..<3 { fixed += le(at, 2) + [0, 0] }
        fixed += le(0, 4)
        return le(4 + fixed.count + data.count, 4) + fixed + data
    }

    // MARK: Pacotes

    private func send(_ type: UInt8, _ body: [UInt8]) throws {
        var i = 0, id: UInt8 = 1
        repeat {
            let part = body[i..<min(i + 4088, body.count)], n = part.count + 8
            i += part.count
            try wire.write([type, i >= body.count ? 1 : 0, UInt8(n >> 8), UInt8(n & 255), 0, 0, id, 0] + part)
            id &+= 1
        } while i < body.count
        packet = []; pos = 0; last = false
    }
    private func more() throws {
        let h = try wire.read(8)
        packet = try wire.read(max(0, Int(h[2]) << 8 + Int(h[3]) - 8)); pos = 0; last = h[1] & 1 == 1
    }
    private func message() throws -> [UInt8] { var b: [UInt8] = []; repeat { try more(); b += packet } while !last; pos = packet.count; return b }
    private func take(_ n: Int) throws -> [UInt8] {
        if packet.count - pos >= n { defer { pos += n }; return Array(packet[pos..<(pos + n)]) }
        var out: [UInt8] = []; out.reserveCapacity(min(n, 1 << 20))
        while out.count < n {
            if pos == packet.count { guard !last else { throw QueryError("A resposta do SQL Server veio incompleta.") }; try more() }
            let k = min(n - out.count, packet.count - pos)
            out += packet[pos..<(pos + k)]; pos += k
        }
        return out
    }
    private func int(_ n: Int) throws -> Int { Self.int(try take(n)[...]) }
    private static func int(_ b: ArraySlice<UInt8>) -> Int { b.reversed().reduce(0) { $0 << 8 | Int($1) } }
    private static func signed(_ b: ArraySlice<UInt8>) -> Int {
        let bits = b.count * 8, v = b.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return bits == 64 ? Int(Int64(bitPattern: v)) : v >> (bits - 1) & 1 == 1 ? Int(v) - 1 << bits : Int(v)
    }
    private func text(_ lengthSize: Int) throws -> String { Decode.utf16(try take(int(lengthSize) * 2)[...]) }

    // MARK: Consulta

    func run(_ sql: String) throws -> RawResult {
        try send(0x01, Self.le(22, 4) + Self.le(18, 4) + Self.le(2, 2) + Self.le(0, 8) + Self.le(1, 4) + Self.ucs2(sql))
        do { return try result() } catch is CancellationError { stop(); throw CancellationError() }
    }
    /// Aviso de atenção: o servidor interrompe a consulta.
    private func stop() { try? wire.write([6, 1, 0, 8, 0, 0, 1, 0]) }

    private struct Kind { var id: UInt8, size = 0, scale = 0, precision = 0, utf8 = false }

    private func result() throws -> RawResult {
        var out = RawResult(), kinds: [Kind] = [], failed: DatabaseError?, closed = false
        while !(last && pos == packet.count) {
            let t = try int(1)
            switch t {
            case 0x81:
                // Só o primeiro resultado interessa.
                closed = !out.columns.isEmpty; kinds = []
                let n = try int(2)
                for _ in 0..<(n == 0xFFFF ? 0 : n) {
                    _ = try take(6)
                    let k = try kind()
                    if [0x22, 0x23, 0x63].contains(k.id) { for _ in 0..<(try int(1)) { _ = try text(2) } }
                    let name = try text(1); kinds.append(k)
                    if !closed { out.columns.append(Self.column(name, k)) }
                }
            case 0xD1: let r = try kinds.map(value); if !closed { out.rows.append(r) }
            case 0xD2:
                let map = try take((kinds.count + 7) / 8)
                var r: [Cell] = []; r.reserveCapacity(kinds.count)
                for (i, k) in kinds.enumerated() { r.append(map[i / 8] >> (i % 8) & 1 == 1 ? .text("") : try value(k)) }
                if !closed { out.rows.append(r) }
            case 0xAA:
                _ = try int(2)
                let number = try int(4); _ = try take(2)
                let m = try text(2); _ = try text(1); _ = try text(1)
                let line = try int(4)
                if failed == nil { failed = DatabaseError(code: String(number), message: m, detail: "Erro \(number), linha \(line)") }
            case 0xAB, 0xE3, 0xAD, 0xA9, 0xA4, 0xA5: _ = try take(int(2))
            case 0xFD, 0xFE, 0xFF: _ = try take(12)
            case 0x79: _ = try take(4)
            default: throw QueryError("O SQL Server respondeu algo que o Meu Query não reconhece (\(t)).")
            }
        }
        if let failed { throw failed }
        return out
    }

    private func kind() throws -> Kind {
        var k = Kind(id: UInt8(try int(1)))
        switch k.id {
        case 0x1F, 0x28: break
        case 0x30, 0x32: k.size = 1
        case 0x34: k.size = 2
        case 0x38, 0x3A, 0x3B, 0x7A: k.size = 4
        case 0x3C, 0x3D, 0x3E, 0x7F: k.size = 8
        case 0x24, 0x26, 0x68, 0x6D, 0x6E, 0x6F: k.size = try int(1)
        case 0x6A, 0x6C: k.size = try int(1); k.precision = try int(1); k.scale = try int(1)
        case 0x29, 0x2A, 0x2B: k.scale = try int(1)
        case 0xA5, 0xAD: k.size = try int(2)
        case 0xA7, 0xAF, 0xE7, 0xEF: k.size = try int(2); k.utf8 = try int(5) >> 26 & 1 == 1
        case 0x23, 0x63: k.size = try int(4); k.utf8 = try int(5) >> 26 & 1 == 1
        case 0x22, 0x62: k.size = try int(4)
        case 0xF1: k.size = 0xFFFF; if try int(1) == 1 { _ = try text(1); _ = try text(1); _ = try text(2) }
        case 0xF0: _ = try int(2); k.size = 0xFFFF; for _ in 0..<3 { _ = try text(1) }; _ = try text(2)
        default: throw QueryError("A consulta tem uma coluna de tipo que o Meu Query não conhece (\(k.id)). Converta com CAST para varchar.")
        }
        return k
    }
    private static func column(_ name: String, _ k: Kind) -> Column {
        let n = name.uppercased()
        switch k.id {
        case 0x32, 0x68: return Column(name: n, title: n, type: "L", size: 1)
        case 0x30, 0x34, 0x38, 0x7F, 0x26, 0x3B, 0x3E, 0x6D, 0x3C, 0x7A, 0x6E: return Column(name: n, title: n, type: "N", size: 15)
        case 0x6A, 0x6C: return Column(name: n, title: n, type: "N", size: k.precision, decimals: k.scale)
        case 0xA5, 0xAD, 0x22, 0xF0: return Column(name: n, title: n, type: "M", size: 10)
        case 0xA7, 0xAF: return Column(name: n, title: n, type: k.size == 0xFFFF ? "M" : "C", size: k.size == 0xFFFF ? 10 : k.size)
        case 0xE7, 0xEF: return Column(name: n, title: n, type: k.size == 0xFFFF ? "M" : "C", size: k.size == 0xFFFF ? 10 : k.size / 2)
        case 0x23, 0x63, 0xF1: return Column(name: n, title: n, type: "M", size: 10)
        default: return Column(name: n, title: n, type: "C")
        }
    }

    private func value(_ k: Kind) throws -> Cell {
        switch k.id {
        case 0x1F: return .text("")
        case 0x30, 0x32, 0x34, 0x38, 0x3A, 0x3B, 0x7A, 0x3C, 0x3D, 0x3E, 0x7F: return Self.cell(k, try take(k.size)[...])
        case 0x22, 0x23, 0x63:
            let p = try int(1); if p == 0 { return .text("") }
            _ = try take(p + 8)
            return Self.cell(k, try take(int(4))[...])
        case 0x62:
            let n = try int(4); if n == 0 { return .text("") }
            // sql_variant: tipo, tamanho das propriedades, propriedades e valor.
            let b = try take(n), props = Array(b[2..<(2 + Int(b[1]))])
            var v = Kind(id: b[0])
            if [0x6A, 0x6C].contains(v.id), props.count > 1 { v.scale = Int(props[1]) }
            if [0x29, 0x2A, 0x2B].contains(v.id) { v.scale = Int(props.first ?? 7) }
            if [0xA7, 0xAF].contains(v.id), props.count > 3 { v.utf8 = props[3] >> 2 & 1 == 1 }
            return Self.cell(v, b[(2 + props.count)...])
        case 0xA5, 0xAD, 0xA7, 0xAF, 0xE7, 0xEF, 0xF1, 0xF0:
            if k.size == 0xFFFF {
                if try take(8).allSatisfy({ $0 == 0xFF }) { return .text("") }
                var b: [UInt8] = []
                while case let n = try int(4), n > 0 { b += try take(n) }
                return Self.cell(k, b[...])
            }
            let n = try int(2)
            return n == 0xFFFF ? .text("") : Self.cell(k, try take(n)[...])
        default:
            let n = try int(1)
            return n == 0 ? .text("") : Self.cell(k, try take(n)[...])
        }
    }
    private static func cell(_ k: Kind, _ b: ArraySlice<UInt8>) -> Cell {
        let s = b.startIndex
        switch k.id {
        case 0x32, 0x68: return .bool(b.first != 0)
        case 0x30: return .number(Double(b[s]))
        case 0x26 where b.count == 1: return .number(Double(b[s]))
        case 0x34, 0x38, 0x7F, 0x26: return Decode.number(String(signed(b)))
        case 0x3B, 0x3E, 0x6D:
            if b.count == 4 { return .number(Double("\(Float(bitPattern: UInt32(int(b))))") ?? 0) }
            return .number(Double(bitPattern: b.reversed().reduce(0) { $0 << 8 | UInt64($1) }))
        case 0x3C, 0x7A, 0x6E:
            let v = b.count == 4 ? signed(b) : signed(b[s..<(s + 4)]) << 32 | int(b[(s + 4)...])
            return Decode.number(point(String(abs(v)), 4, v < 0))
        case 0x6A, 0x6C:
            // Magnitude de até 16 bytes, convertida para decimal na mão.
            var digits: [UInt8] = [0]
            for x in b.dropFirst().reversed() {
                var carry = Int(x)
                for i in digits.indices { let v = Int(digits[i]) * 256 + carry; digits[i] = UInt8(v % 10); carry = v / 10 }
                while carry > 0 { digits.append(UInt8(carry % 10)); carry /= 10 }
            }
            return Decode.number(point(digits.reversed().map(String.init).joined(), k.scale, b[s] == 0))
        case 0x3D where b.count == 8, 0x6F where b.count == 8:
            let t = int(b[(s + 4)...]), ms = (t * 10 + 1) / 3
            return .text(date(signed(b[s..<(s + 4)]) + 693595) + " " + clock(ms / 1000) + (ms % 1000 == 0 ? "" : String(format: ".%03d", ms % 1000)))
        case 0x3A, 0x6F: return .text(date(int(b[s..<(s + 2)]) + 693595) + " " + clock(int(b[(s + 2)...]) * 60))
        case 0x28: return .text(date(int(b)))
        case 0x29: return .text(time(b, k.scale))
        case 0x2A: return .text(date(int(b.suffix(3))) + " " + time(b.dropLast(3), k.scale))
        case 0x2B:
            // Gravado em UTC, com o fuso em minutos no fim.
            let zone = signed(b.suffix(2)), unit = Int(pow(10, Double(k.scale))), day = 86400 * unit
            let total = int(b.dropLast(2).suffix(3)) * day + int(b.dropLast(5)) + zone * 60 * unit
            let f = total % day
            return .text(date(total / day) + " " + clock(f / unit) + fraction(f % unit, k.scale) + String(format: " %@%02d:%02d", zone < 0 ? "-" : "+", abs(zone) / 60, abs(zone) % 60))
        case 0x24:
            let h = [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15].map { String(format: "%02X", b[s + $0]) }.joined()
            var u = h; for i in [20, 16, 12, 8] { u.insert("-", at: u.index(u.startIndex, offsetBy: i)) }
            return .text(u)
        case 0xA7, 0xAF, 0x23: return Decode.text(k.utf8 ? String(decoding: b, as: UTF8.self) : Decode.cp1252(b))
        case 0xE7, 0xEF, 0x63, 0xF1: return Decode.text(Decode.utf16(b))
        default: return Decode.binary(Array(b))
        }
    }
    private static func point(_ digits: String, _ scale: Int, _ negative: Bool) -> String {
        guard scale > 0 else { return (negative ? "-" : "") + digits }
        let d = String(repeating: "0", count: max(0, scale + 1 - digits.count)) + digits
        return (negative ? "-" : "") + d.dropLast(scale) + "." + d.suffix(scale)
    }
    /// Dias desde 01/01/0001 para AAAA-MM-DD.
    static func date(_ days: Int) -> String {
        let z = days + 306, era = z / 146097, doe = z - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365, doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153
        let m = mp < 10 ? mp + 3 : mp - 9
        return String(format: "%04d-%02d-%02d", yoe + era * 400 + (m <= 2 ? 1 : 0), m, doy - (153 * mp + 2) / 5 + 1)
    }
    private static func clock(_ s: Int) -> String { String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
    private static func fraction(_ f: Int, _ scale: Int) -> String { f == 0 || scale == 0 ? "" : "." + String(repeating: "0", count: max(0, scale - String(f).count)) + String(f) }
    private static func time(_ b: ArraySlice<UInt8>, _ scale: Int) -> String {
        let v = int(b), unit = Int(pow(10, Double(scale)))
        return clock(v / unit) + fraction(v % unit, scale)
    }

    /// Porta de uma instância nomeada, informada pelo SQL Server Browser (UDP 1434).
    static func port(host: String, instance: String) throws -> Int {
        let problem = QueryError("O SQL Server não informou a porta da instância “\(instance)”. Confira o nome e a VPN, ou preencha a porta no ambiente.")
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_DGRAM
        guard getaddrinfo(host, "1434", &hints, &list) == 0, let a = list?.pointee else { throw QueryError("Servidor não encontrado: \(host). Confira o endereço e a VPN.") }
        defer { freeaddrinfo(list) }
        let s = socket(a.ai_family, a.ai_socktype, a.ai_protocol); guard s >= 0 else { throw problem }
        defer { Darwin.close(s) }
        let ask = [4] + Array(instance.utf8) + [0]
        for _ in 0..<2 {
            guard sendto(s, ask, ask.count, 0, a.ai_addr, a.ai_addrlen) > 0 else { throw problem }
            var p = pollfd(fd: s, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 2000) > 0 else { continue }
            var b = [UInt8](repeating: 0, count: 4096)
            let n = recv(s, &b, b.count, 0); guard n > 3 else { continue }
            let f = String(decoding: b[3..<n], as: UTF8.self).components(separatedBy: ";")
            if let i = f.firstIndex(of: "tcp"), i + 1 < f.count, let port = Int(f[i + 1]) { return port }
        }
        throw problem
    }
}
