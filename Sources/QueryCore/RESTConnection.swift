import Foundation

/// Conversa com o fonte protheus/meuquery.tlpp pelo REST do Protheus.
public struct RESTConnection: Connection {
    let env: Env, tokens: ProtheusTokens
    public init(env: Env, tokens: ProtheusTokens) { self.env = env; self.tokens = tokens }

    private func send(_ route: String, _ body: [String: Any], token: String?, timeout: TimeInterval) async throws -> Response {
        guard let url = URL(string: try env.base() + "/api/v1/meuquery/" + route) else { throw QueryError("URL inválida: \(env.baseUrl)") }
        var h = [("Content-Type", "application/json; charset=utf-8"), ("Accept", "application/json")]
        h.append(("Authorization", token.map { "Bearer " + $0 } ?? "Basic " + Data("\(env.user):\(env.password)".utf8).base64EncodedString()))
        let c = env.company.trimmingCharacters(in: .whitespaces), f = env.branch.trimmingCharacters(in: .whitespaces)
        if !c.isEmpty { h.append(("tenantId", f.isEmpty ? c : c + "," + f)) }
        return try await HTTP.send(Prepared(method: "POST", url: url, headers: h, body: try JSONSerialization.data(withJSONObject: body)), allowInvalidCert: env.allowInvalidCert, timeout: timeout)
    }

    private func call(_ route: String, _ body: [String: Any], timeout: TimeInterval = 60) async throws -> [String: Any] {
        // Senha em branco é aceita: é comum em base de desenvolvimento.
        guard !env.user.isEmpty else { throw QueryError("Preencha o usuário do ambiente “\(env.name)”.") }
        var r: Response
        if env.auth == .token {
            let (t, fresh) = try await tokens.token(env)
            r = try await send(route, body, token: t, timeout: timeout)
            // Token guardado que o servidor recusou: pede outro e repete uma vez.
            if r.status == 401, !fresh { r = try await send(route, body, token: try await tokens.token(env, forceNew: true).0, timeout: timeout) }
        } else { r = try await send(route, body, token: nil, timeout: timeout) }

        let text = r.text.0, j = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
        if (200..<300).contains(r.status) {
            guard let j else { throw QueryError("O servidor respondeu algo que não é do Meu Query. Confira a URL base: ela normalmente termina em /rest.", detail: String(text.prefix(4000))) }
            return j
        }
        let message = (j?["message"] ?? j?["errorMessage"] ?? j?["detailedMessage"]) as? String ?? ""
        let detail = [message, j?["detail"] as? String ?? (j == nil ? String(text.prefix(4000)) : ""), (j?["sqlExecutado"] as? String).map { "SQL enviado ao banco:\n" + $0 } ?? ""].filter { !$0.isEmpty }.joined(separator: "\n\n")
        switch r.status {
        case 401, 403: throw QueryError("O Protheus recusou o usuário ou a senha do ambiente “\(env.name)”.", detail: detail)
        // Só a rota estrutura tem 404 próprio, para tabela fora do dicionário.
        case 404 where !(route == "estrutura" && j?["code"] != nil && message.contains("dicion")):
            throw QueryError("O fonte meuquery.tlpp não respondeu neste ambiente. Compile o fonte e reinicie o REST, ou confira a URL base, que normalmente termina em /rest.", detail: detail)
        case 503: throw QueryError("O REST do Protheus está ocupado com outras consultas. Espere um pouco e tente de novo.", detail: detail)
        default: throw QueryError(message.isEmpty ? "O servidor respondeu HTTP \(r.status)." : ServerMessage.short(message), detail: detail)
        }
    }
    private func str(_ v: Any?) -> String { v as? String ?? (v as? NSNumber)?.stringValue ?? "" }
    private func int(_ v: Any?) -> Int { (v as? NSNumber)?.intValue ?? 0 }

    public func execute(_ sql: String, limit: Int, skip: Int) async throws -> ResultPage {
        let j = try await call("executar", ["sql": sql, "limite": limit, "pular": skip], timeout: 600)
        guard let cols = j["colunas"] as? [[String: Any]], let lines = j["linhas"] as? [[Any]] else { throw QueryError("A resposta veio sem colunas ou linhas. A versão do fonte meuquery.tlpp pode ser outra.") }
        let columns = cols.map { Column(name: str($0["nome"]), title: str($0["titulo"]), type: str($0["tipo"]), size: int($0["tamanho"]), decimals: int($0["decimais"])) }
        let rows = lines.map { l in
            var row = l.map { v -> Cell in
                if let s = v as? String { return .text(s) }
                if let n = v as? NSNumber { return CFGetTypeID(n) == CFBooleanGetTypeID() ? .bool(n.boolValue) : .number(n.doubleValue) }
                return .text("")
            }
            if row.count < columns.count { row += repeatElement(.text(""), count: columns.count - row.count) }
            return row
        }
        return ResultPage(columns: columns, rows: rows, hasMore: j["temMais"] as? Bool ?? false, ms: int(j["ms"]), executedSQL: str(j["sqlExecutado"]))
    }
    public func tables(_ search: String) async throws -> (items: [TableInfo], hasMore: Bool) {
        let j = try await call("tabelas", ["busca": search])
        return ((j["tabelas"] as? [[String: Any]] ?? []).map { TableInfo(alias: str($0["alias"]), name: str($0["nome"]), title: str($0["descricao"])) }, j["temMais"] as? Bool ?? false)
    }
    public func structure(_ alias: String) async throws -> TableStructure {
        let j = try await call("estrutura", ["alias": alias])
        return TableStructure(alias: str(j["alias"]), name: str(j["nome"]), title: str(j["descricao"]),
            fields: (j["campos"] as? [[String: Any]] ?? []).map { FieldInfo(name: str($0["nome"]), title: str($0["titulo"]), description: str($0["descricao"]), type: str($0["tipo"]), size: int($0["tamanho"]), decimals: int($0["decimais"]), virtual: $0["virtual"] as? Bool ?? false) },
            indexes: (j["indices"] as? [[String: Any]] ?? []).map { IndexInfo(order: str($0["ordem"]), key: str($0["chave"]), description: str($0["descricao"])) })
    }
    public func info() async throws -> ServerInfo {
        let j = try await call("versao", [:])
        return ServerInfo(version: str(j["versao"]), database: str(j["banco"]), company: str(j["empresa"]), branch: str(j["filial"]))
    }
}

public enum ServerMessage {
    /// O DBAccess junta à mensagem do banco um despejo da conexão (thread, IP, memória). Fica só o começo.
    public static func short(_ s: String) -> String {
        var t = s
        for cut in ["( From ", "Thread ID ["] { if let r = t.range(of: cut) { t = String(t[..<r.lowerBound]) } }
        let lines = t.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "Error while executing the query" && !$0.hasPrefix("Error : 1 (00000)") }
            .map { l in l.range(of: "ERROR: ").map { String(l[$0.upperBound...]) } ?? l }
        let out = lines.joined(separator: "\n")
        return out.isEmpty ? s : out
    }
}
