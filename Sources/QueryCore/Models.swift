import Foundation

public struct QueryError: LocalizedError {
    public let message: String
    /// Texto completo do servidor, quando a mensagem foi resumida.
    public var detail: String?
    public init(_ m: String, detail: String? = nil) { message = m; self.detail = detail }
    public var errorDescription: String? { message }
}

public enum AuthKind: String, Codable, CaseIterable, Sendable { case basic, token }

public enum ConnectionKind: String, Codable, CaseIterable, Sendable {
    case rest, sqlServer, postgres
    public var isDatabase: Bool { self != .rest }
}

public struct Env: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name: String
    public var kind = ConnectionKind.rest
    /// Só no REST.
    public var baseUrl = ""
    /// Só na conexão direta. O servidor aceita instância: SERVIDOR\INSTANCIA.
    public var host = "", port = "", database = ""
    public var auth = AuthKind.basic
    public var user = ""
    /// Fica no Keychain.
    public var password = ""
    public var company = ""
    public var branch = ""
    public var allowInvalidCert = false
    public init(name: String) { self.name = name }

    /// Tolera campo ausente: arquivo gravado por versão anterior não tem todos.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ k: CodingKeys, _ d: T) throws -> T { try c.decodeIfPresent(T.self, forKey: k) ?? d }
        id = try c.decode(UUID.self, forKey: .id); name = try c.decode(String.self, forKey: .name)
        kind = try get(.kind, .rest); baseUrl = try get(.baseUrl, ""); host = try get(.host, ""); port = try get(.port, ""); database = try get(.database, "")
        auth = try get(.auth, .basic); user = try get(.user, ""); password = try get(.password, "")
        company = try get(.company, ""); branch = try get(.branch, ""); allowInvalidCert = try get(.allowInvalidCert, false)
    }

    /// Falta o endereço: ainda não dá para conectar.
    public var isIncomplete: Bool { (kind.isDatabase ? host : baseUrl).trimmingCharacters(in: .whitespaces).isEmpty }

    /// Servidor, instância e porta. Aceita também o jeito do SQL Server de escrever a porta: SERVIDOR,1433.
    func server() throws -> (host: String, instance: String?, port: Int?) {
        var h = host.trimmingCharacters(in: .whitespaces), p = port.trimmingCharacters(in: .whitespaces), instance: String?
        if let i = h.lastIndex(of: ",") { if p.isEmpty { p = h[h.index(after: i)...].trimmingCharacters(in: .whitespaces) }; h = String(h[..<i]) }
        if let i = h.firstIndex(of: "\\") { instance = String(h[h.index(after: i)...]); h = String(h[..<i]) }
        guard !h.isEmpty else { throw QueryError("Preencha o servidor do ambiente “\(name)”.") }
        if p.isEmpty { return (h, instance?.isEmpty == false ? instance : nil, nil) }
        guard let n = Int(p), (1...65535).contains(n) else { throw QueryError("Porta inválida no ambiente “\(name)”: \(p)") }
        return (h, instance, n)
    }
}

/// Aba do editor.
public struct Sheet: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name: String
    public var sql: String
    /// Consulta salva que deu origem à aba.
    public var saved: UUID?
    public init(name: String, sql: String = "", saved: UUID? = nil) { self.name = name; self.sql = sql; self.saved = saved }
}

public struct SavedQuery: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name: String
    public var sql: String
    public init(name: String, sql: String) { self.name = name; self.sql = sql }
}

public struct HistoryEntry: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var date = Date()
    public var sql: String
    public var env: String
    /// Nulo quando a consulta falhou.
    public var rows: Int?
    public var ms: Int
    public init(sql: String, env: String, rows: Int?, ms: Int) { self.sql = sql; self.env = env; self.rows = rows; self.ms = ms }
}

public struct Column: Equatable, Sendable {
    public var name, title, type: String
    public var size, decimals: Int
    public init(name: String, title: String, type: String, size: Int = 0, decimals: Int = 0) {
        self.name = name; self.title = title; self.type = type; self.size = size; self.decimals = decimals
    }
}

public enum Cell: Equatable, Sendable { case text(String), number(Double), bool(Bool) }

public struct ResultPage: Sendable {
    public var columns: [Column]
    public var rows: [[Cell]]
    public var hasMore: Bool
    /// Tempo no servidor.
    public var ms: Int
    public var executedSQL: String
}

public struct TableInfo: Identifiable, Equatable, Hashable, Sendable {
    public var alias, name, title: String
    public var id: String { alias }
}
public struct FieldInfo: Identifiable, Equatable, Sendable {
    public var name, title, description, type: String
    public var size, decimals: Int
    public var virtual: Bool
    public var id: String { name }
}
public struct IndexInfo: Identifiable, Equatable, Sendable {
    public var order, key, description: String
    public var id: String { order }
}
public struct TableStructure: Equatable, Sendable {
    public var alias, name, title: String
    public var fields: [FieldInfo]
    public var indexes: [IndexInfo]
}
public struct ServerInfo: Equatable, Sendable { public var version, database, company, branch: String }

/// O que as telas precisam de um ambiente, seja pelo REST do Protheus ou direto no banco.
public protocol Connection: Sendable {
    func execute(_ sql: String, limit: Int, skip: Int) async throws -> ResultPage
    func tables(_ search: String) async throws -> (items: [TableInfo], hasMore: Bool)
    func structure(_ alias: String) async throws -> TableStructure
    func info() async throws -> ServerInfo
}
