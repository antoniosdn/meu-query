import Foundation
import Security

/// Erro devolvido pelo próprio banco, com o código dele.
struct DatabaseError: Error { let code: String, message: String, detail: String }

/// Aviso de cancelamento, lido pela thread que conversa com o banco.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock(); private var on = false
    var isSet: Bool { lock.withLock { on } }
    func set() { lock.withLock { on = true } }
}

/// Conexão TCP bloqueante, com TLS opcional. Usada por uma thread só.
final class Wire {
    private var fd: Int32 = -1
    private let cancel: CancelFlag, host: String
    private var buffer: [UInt8] = [], pos = 0
    private var tls: SSLContext?, failure: Error?
    /// SQL Server: durante a negociação, o TLS viaja dentro de pacotes do próprio protocolo.
    private var wrapped = false, pendingOut: [UInt8] = [], pendingIn: [UInt8] = []
    var deadline: Date

    init(host: String, port: Int, cancel: CancelFlag, timeout: TimeInterval = 600) throws {
        self.host = host; self.cancel = cancel; deadline = Date().addingTimeInterval(15)
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(host, String(port), &hints, &list) == 0 else { throw QueryError("Servidor não encontrado: \(host). Confira o endereço e a VPN.") }
        defer { freeaddrinfo(list) }
        var a = list
        while let i = a, fd < 0 { try open(i.pointee); a = i.pointee.ai_next }
        guard fd >= 0 else { throw QueryError("Sem resposta de \(host) na porta \(port). Confira o endereço, a porta, a VPN e se o servidor aceita conexão externa.") }
        deadline = Date().addingTimeInterval(timeout)
    }
    deinit { close() }
    func close() { if fd >= 0 { Darwin.close(fd); fd = -1 } }

    private func open(_ a: addrinfo) throws {
        let s = socket(a.ai_family, a.ai_socktype, a.ai_protocol)
        guard s >= 0 else { return }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, 4); setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, 4)
        _ = fcntl(s, F_SETFL, O_NONBLOCK)
        let limit = Date().addingTimeInterval(8)
        if connect(s, a.ai_addr, a.ai_addrlen) != 0 {
            guard errno == EINPROGRESS else { Darwin.close(s); return }
            var p = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
            while poll(&p, 1, 200) == 0 {
                if cancel.isSet { Darwin.close(s); throw CancellationError() }
                if Date() > limit { Darwin.close(s); return }
            }
            var e: Int32 = 0, n = socklen_t(4)
            getsockopt(s, SOL_SOCKET, SO_ERROR, &e, &n)
            guard e == 0 else { Darwin.close(s); return }
        }
        fd = s
    }

    // MARK: Socket

    private func wait(_ event: Int32) throws {
        var p = pollfd(fd: fd, events: Int16(event), revents: 0)
        while true {
            if cancel.isSet { throw CancellationError() }
            if Date() > deadline { throw QueryError("O banco demorou demais para responder.") }
            if poll(&p, 1, 200) != 0 { return }
        }
    }
    private func rawWrite(_ b: [UInt8]) throws {
        var i = 0
        while i < b.count {
            let n = b.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + i, b.count - i, 0) }
            if n > 0 { i += n } else if errno == EAGAIN || errno == EINTR { try wait(POLLOUT) } else { throw QueryError("A conexão com o banco caiu.") }
        }
    }
    private func rawRead(_ n: Int) throws -> [UInt8] {
        while buffer.count - pos < n {
            if pos > 0 { buffer.removeFirst(pos); pos = 0 }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let r = Darwin.recv(fd, &chunk, chunk.count, 0)
            if r > 0 { buffer.append(contentsOf: chunk[0..<r]) }
            else if r < 0, errno == EAGAIN || errno == EINTR { try wait(POLLIN) }
            else { throw QueryError("O banco encerrou a conexão.") }
        }
        defer { pos += n }
        return Array(buffer[pos..<(pos + n)])
    }

    // MARK: Leitura e escrita

    func write(_ b: [UInt8]) throws {
        guard let tls else { return try rawWrite(b) }
        try Self.secure { try $0.write(tls, b, self) }
    }
    func read(_ n: Int) throws -> [UInt8] {
        if cancel.isSet { throw CancellationError() }
        guard n > 0 else { return [] }
        guard let tls else { return try rawRead(n) }
        return try Self.secure { try $0.read(tls, n, self) }
    }
    /// `tds`: negocia dentro de pacotes do SQL Server.
    func startTLS(allowInvalidCert: Bool, tds: Bool = false) throws {
        wrapped = tds
        tls = try Self.secure { try $0.handshake(self, host, allowInvalidCert) }
        wrapped = false
    }

    fileprivate func tlsRead(_ out: UnsafeMutableRawPointer, _ n: Int) -> OSStatus {
        do {
            let b: [UInt8]
            if wrapped {
                try flushWrapped()
                while pendingIn.count < n {
                    let h = try rawRead(8)
                    pendingIn += try rawRead(max(0, Int(h[2]) << 8 + Int(h[3]) - 8))
                }
                b = Array(pendingIn[0..<n]); pendingIn.removeFirst(n)
            } else { b = try rawRead(n) }
            b.withUnsafeBytes { out.copyMemory(from: $0.baseAddress!, byteCount: n) }
            return errSecSuccess
        } catch { failure = error; return errSSLClosedAbort }
    }
    fileprivate func tlsWrite(_ b: [UInt8]) -> OSStatus {
        do { if wrapped { pendingOut += b } else { try rawWrite(b) }; return errSecSuccess }
        catch { failure = error; return errSSLClosedAbort }
    }
    fileprivate func flushWrapped() throws {
        while !pendingOut.isEmpty {
            let part = Array(pendingOut.prefix(4088)); pendingOut.removeFirst(part.count)
            let n = part.count + 8
            try rawWrite([0x12, pendingOut.isEmpty ? 1 : 0, UInt8(n >> 8), UInt8(n & 255), 0, 0, 1, 0] + part)
        }
    }
    fileprivate func check(_ s: OSStatus) throws {
        guard s != errSecSuccess else { return }
        if let f = failure { failure = nil; throw f }
        throw QueryError("Falha na conexão segura com o banco: \(SecCopyErrorMessageString(s, nil) as String? ?? "\(s)")")
    }

    // O Secure Transport é antigo, mas é o único TLS do macOS que aceita ser ligado no meio de uma conexão,
    // como os dois bancos exigem. O protocolo abaixo só evita um aviso de compilação em cada uso.
    private static func secure<T>(_ f: (any SecureLayer.Type) throws -> T) rethrows -> T { try f(SecureTransport.self) }
}

private protocol SecureLayer {
    static func handshake(_ w: Wire, _ host: String, _ allowInvalid: Bool) throws -> SSLContext
    static func read(_ c: SSLContext, _ n: Int, _ w: Wire) throws -> [UInt8]
    static func write(_ c: SSLContext, _ b: [UInt8], _ w: Wire) throws
}
private enum SecureTransport: SecureLayer {
    @available(macOS, deprecated: 10.15)
    static func handshake(_ w: Wire, _ host: String, _ allowInvalid: Bool) throws -> SSLContext {
        guard let c = SSLCreateContext(nil, .clientSide, .streamType) else { throw QueryError("Não foi possível iniciar a conexão segura.") }
        SSLSetIOFuncs(c, { r, d, n in Unmanaged<Wire>.fromOpaque(r).takeUnretainedValue().tlsRead(d, n.pointee) },
                      { r, d, n in Unmanaged<Wire>.fromOpaque(r).takeUnretainedValue().tlsWrite(Array(UnsafeRawBufferPointer(start: d, count: n.pointee))) })
        SSLSetConnection(c, Unmanaged.passUnretained(w).toOpaque())
        // TLS 1.0 fica aceito por causa de SQL Server antigo.
        SSLSetProtocolVersionMin(c, .tlsProtocol1); SSLSetProtocolVersionMax(c, .tlsProtocol12)
        SSLSetPeerDomainName(c, host, host.utf8.count)
        SSLSetSessionOption(c, .breakOnServerAuth, true)
        var s = SSLHandshake(c)
        if s == errSSLPeerAuthCompleted {
            if !allowInvalid {
                var t: SecTrust?; SSLCopyPeerTrust(c, &t)
                guard let t else { throw QueryError("O servidor não apresentou certificado.") }
                SecTrustSetPolicies(t, SecPolicyCreateSSL(true, host as CFString))
                var e: CFError?
                guard SecTrustEvaluateWithError(t, &e) else {
                    throw QueryError("O certificado do banco não é confiável. É comum em servidor interno: se você confia nele, ligue “Aceitar certificado inválido” no ambiente.", detail: e.map { CFErrorCopyDescription($0) as String })
                }
            }
            s = SSLHandshake(c)
        }
        try w.check(s); try w.flushWrapped()
        return c
    }
    @available(macOS, deprecated: 10.15)
    static func read(_ c: SSLContext, _ n: Int, _ w: Wire) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: n), got = 0
        while got < n {
            var k = 0
            let s = out.withUnsafeMutableBytes { SSLRead(c, $0.baseAddress! + got, n - got, &k) }
            got += k
            if s != errSecSuccess { try w.check(s) }
        }
        return out
    }
    @available(macOS, deprecated: 10.15)
    static func write(_ c: SSLContext, _ b: [UInt8], _ w: Wire) throws {
        var done = 0
        while done < b.count {
            var k = 0
            let s = b.withUnsafeBytes { SSLWrite(c, $0.baseAddress! + done, b.count - done, &k) }
            done += k
            try w.check(s)
        }
    }
}

/// Linha crua de resultado, comum aos dois bancos.
struct RawResult { var columns: [Column] = [], rows: [[Cell]] = [] }

enum Decode {
    private static let high: [UInt16] = [0x20AC, 0x81, 0x201A, 0x192, 0x201E, 0x2026, 0x2020, 0x2021, 0x2C6, 0x2030, 0x160, 0x2039, 0x152, 0x8D, 0x17D, 0x8F,
                                         0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x2DC, 0x2122, 0x161, 0x203A, 0x153, 0x9D, 0x17E, 0x178]
    /// Windows-1252 sem falhar nos cinco códigos sem uso, que aparecem em texto criptografado do Protheus.
    static func cp1252<C: Collection>(_ b: C) -> String where C.Element == UInt8 {
        String(decoding: b.map { (0x80...0x9F).contains($0) ? high[Int($0) - 0x80] : UInt16($0) }, as: UTF16.self)
    }
    static func utf16(_ b: ArraySlice<UInt8>) -> String {
        var u: [UInt16] = []; u.reserveCapacity(b.count / 2)
        var i = b.startIndex
        while i + 1 < b.endIndex { u.append(UInt16(b[i]) | UInt16(b[i + 1]) << 8); i += 2 }
        return String(decoding: u, as: UTF16.self)
    }
    /// O Protheus completa os textos com espaços até o tamanho do campo.
    static func text(_ s: String) -> Cell {
        var u = Substring(s); while u.last == " " { u.removeLast() }
        return .text(String(u))
    }
    /// Memo do Protheus fica em coluna binária. Conteúdo que não é texto aparece em hexadecimal.
    static func binary(_ b: [UInt8]) -> Cell {
        var t = b[...]; while t.last == 0 { t.removeLast() }
        if t.contains(where: { $0 < 32 && !(9...13).contains($0) }) { return .text("0x" + b.prefix(4096).map { String(format: "%02X", $0) }.joined() + (b.count > 4096 ? "…" : "")) }
        return text(cp1252(t))
    }
    /// Número exato; com mais de 15 dígitos vira texto, para não perder os últimos.
    static func number(_ s: String) -> Cell {
        let digits = s.drop { !("1"..."9").contains($0) }.filter(\.isNumber).count
        return digits <= 15 ? Double(s).map(Cell.number) ?? .text(s) : .text(s)
    }
}
