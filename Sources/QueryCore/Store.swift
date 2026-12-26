import Foundation
import Security

public struct AppData: Codable, Sendable {
    public var envs: [Env] = []
    public var activeEnv: UUID?
    public var sheets: [Sheet] = []
    public var activeSheet: UUID?
    public var saved: [SavedQuery] = []
    public var history: [HistoryEntry] = []
    public init() {}

    /// Separa as senhas: devolve os dados sem elas e o dicionário que vai para o Keychain.
    public func split() -> (AppData, [String: String]) {
        var d = self, s: [String: String] = [:]
        for i in d.envs.indices where !d.envs[i].password.isEmpty { s[d.envs[i].id.uuidString] = d.envs[i].password; d.envs[i].password = "" }
        return (d, s)
    }
    public mutating func fill(_ s: [String: String]) { for i in envs.indices { envs[i].password = s[envs[i].id.uuidString] ?? "" } }
}

/// Todos os segredos ficam num único item do Keychain, para o macOS pedir autorização uma vez só.
public final class Vault {
    private let service: String
    /// Falso quando o Keychain negou a leitura: gravar nesse estado apagaria o que está salvo.
    public private(set) var readable = false
    private var last: [String: String] = [:]
    public init(service: String) { self.service = service }
    private var query: [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "segredos"] }

    public func load() throws -> [String: String] {
        var q = query; q[kSecReturnData] = true
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st == errSecItemNotFound { readable = true; return [:] }
        guard st == errSecSuccess, let d = out as? Data, let s = try? JSONDecoder().decode([String: String].self, from: d) else {
            throw QueryError("O Keychain não liberou as senhas salvas (\(SecCopyErrorMessageString(st, nil) as String? ?? "\(st)")). Elas continuam guardadas: feche o app, abra de novo e autorize o acesso.")
        }
        readable = true; last = s
        return s
    }
    public func save(_ s: [String: String]) throws {
        guard s != last else { return }
        guard readable else { throw QueryError("As senhas não foram salvas porque o acesso ao Keychain não foi autorizado. Feche o app, abra de novo e autorize.") }
        let data = try JSONEncoder().encode(s)
        var st = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if st == errSecItemNotFound {
            var q = query; q[kSecValueData] = data; q[kSecAttrLabel] = "Meu Query"
            st = SecItemAdd(q as CFDictionary, nil)
        }
        guard st == errSecSuccess else { throw QueryError("Não foi possível salvar as senhas no Keychain: \(SecCopyErrorMessageString(st, nil) as String? ?? "\(st)")") }
        last = s
    }
}

public final class Store {
    let file: URL, vault: Vault
    /// Falso quando o arquivo existente não pôde ser lido nem preservado.
    private var writable = true
    public init(directory: URL, service: String) {
        file = directory.appendingPathComponent("dados.json"); vault = Vault(service: service)
    }
    /// Devolve os dados e, se algo falhou, um aviso para mostrar.
    public func load() -> (AppData, String?) {
        var data = AppData(), warnings: [String] = []
        if FileManager.default.fileExists(atPath: file.path) {
            do { data = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: file)) }
            catch {
                let copy = file.deletingLastPathComponent().appendingPathComponent("dados-ilegivel-\(Int(Date().timeIntervalSince1970)).json")
                do { try FileManager.default.copyItem(at: file, to: copy); warnings.append("O arquivo de consultas não pôde ser lido. Uma cópia ficou em \(copy.path).") }
                catch { writable = false; warnings.append("O arquivo de consultas não pôde ser lido, e nada será salvo para não apagá-lo: \(file.path)") }
            }
        }
        do { data.fill(try vault.load()) } catch { warnings.append(error.localizedDescription) }
        return (data, warnings.isEmpty ? nil : warnings.joined(separator: "\n\n"))
    }
    public func save(_ d: AppData) throws {
        guard writable else { return }
        let (clean, secrets) = d.split()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(clean).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        // Sem acesso ao Keychain e sem senha digitada não há o que gravar.
        if vault.readable || !secrets.isEmpty { try vault.save(secrets) }
    }
}
