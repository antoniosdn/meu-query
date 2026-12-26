import Foundation

public struct Prepared: Sendable {
    public var method: String
    public var url: URL
    public var headers: [(String, String)]
    public var body: Data?
    public init(method: String, url: URL, headers: [(String, String)], body: Data?) { self.method = method; self.url = url; self.headers = headers; self.body = body }
}

extension Env {
    /// Endereço base validado, sem barra no fim.
    func base() throws -> String {
        var s = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        guard !s.isEmpty else { throw QueryError("Preencha a URL base do ambiente “\(name)”.") }
        if !s.contains("://") { s = "http://" + s }
        guard let u = URL(string: s), ["http", "https"].contains(u.scheme?.lowercased() ?? ""), u.host?.isEmpty == false else { throw QueryError("URL inválida no ambiente “\(name)”: \(s)") }
        return s
    }
}

/// Token OAuth2 do REST do Protheus: pede, guarda em memória e renova sozinho.
public actor ProtheusTokens {
    struct Key: Hashable { let base, user, password: String }
    struct Token { let access: String; let refresh: String?; let expires: Date }
    private var tokens: [Key: Token] = [:]
    public init() {}

    /// Devolve o token e se ele acabou de ser emitido.
    public func token(_ e: Env, forceNew: Bool = false) async throws -> (String, fresh: Bool) {
        let k = Key(base: try e.base(), user: e.user, password: e.password)
        if !forceNew, let t = tokens[k] {
            if t.expires.timeIntervalSinceNow > 60 { return (t.access, false) }
            if let r = t.refresh, let n = try? await ask(k, e, refresh: r) { tokens[k] = n; return (n.access, true) }
            try Task.checkCancellation()
        }
        tokens[k] = nil
        let n = try await ask(k, e, refresh: nil)
        tokens[k] = n
        return (n.access, true)
    }

    private func ask(_ k: Key, _ e: Env, refresh: String?) async throws -> Token {
        // Usuário e senha vão nos headers, não na URL, para não aparecerem em log.
        var path = k.base + "/api/oauth2/v1/token?grant_type=" + (refresh == nil ? "password" : "refresh_token")
        var headers = [("Accept", "application/json"), ("Content-Type", "application/json; charset=UTF-8")]
        if let refresh { path += "&refresh_token=" + (refresh.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? refresh) }
        else { headers += [("grant_type", "password"), ("username", k.user), ("password", k.password)] }
        guard let url = URL(string: path) else { throw QueryError("URL inválida: \(k.base)") }
        let r: Response
        do { r = try await HTTP.send(Prepared(method: "POST", url: url, headers: headers, body: nil), allowInvalidCert: e.allowInvalidCert, followRedirects: false, timeout: 60) }
        catch let x as QueryError { throw QueryError("Não foi possível obter o token. \(x.message)") }
        let j = (try? JSONSerialization.jsonObject(with: Data(r.text.0.utf8))) as? [String: Any]
        guard (200..<300).contains(r.status), let a = j?["access_token"] as? String, !a.isEmpty else {
            let m = (j?["message"] ?? j?["detailedMessage"] ?? j?["errorMessage"]) as? String
            let hint = r.status == 401 || r.status == 403 ? "Confira o usuário e a senha do ambiente." : r.status == 404 ? "Confira a URL base: ela normalmente termina em /rest." : ""
            throw QueryError("O Protheus não emitiu o token (HTTP \(r.status)). " + [m, hint].compactMap { $0 }.joined(separator: " "))
        }
        let s = (j?["expires_in"] as? NSNumber)?.doubleValue ?? (j?["expires_in"] as? String).flatMap(Double.init) ?? 3600
        return Token(access: a, refresh: j?["refresh_token"] as? String, expires: Date().addingTimeInterval(s))
    }
}
