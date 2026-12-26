"""Imita as rotas do meuquery.tlpp para scripts/testar.sh. Escreve a porta no stdout."""
import base64, json, re, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, parse_qs

S = {"valido": None, "n": 0}
BASIC = "Basic " + base64.b64encode("teste:s3nhaç".encode()).decode()
DUMP = 'Error : 1 (42703) (RC=-1) - ERROR: column "nao_existe" does not exist;\nError while executing the query\nError : 1 (00000) (RC=-1) - \n ( From tPostgresConnection::GetQueryFile )\nThread ID [1]\tIP [10.0.0.1]'

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def out(self, code, body, ctype="application/json;charset=utf-8"):
        b = body if isinstance(body, bytes) else json.dumps(body, ensure_ascii=False).encode()
        self.send_response(code); self.send_header("Content-Type", ctype); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_POST(self):
        u = urlsplit(self.path); q = parse_qs(u.query)
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)); auth = self.headers.get("Authorization")
        if u.path == "/rest/api/oauth2/v1/token":
            if q["grant_type"][0] == "password" and self.headers.get("username") != "teste": return self.out(401, {"message": "Usuario invalido"})
            S["n"] += 1; S["valido"] = f"tok{S['n']}"
            return self.out(201, {"access_token": S["valido"], "refresh_token": "r", "expires_in": 3600})
        m = re.fullmatch(r"/rest/api/v1/meuquery/(\w+)", u.path)
        if not m: return self.out(404, b"<html>HTTPREST- Error report</html>", "text/html")
        if auth not in (BASIC, f"Bearer {S['valido']}"): return self.out(401, {"message": "The request requires authentication."})
        j = json.loads(body or b"{}"); emp, _, fil = (self.headers.get("tenantId") or "").partition(",")
        getattr(self, m[1], lambda j, e, f: self.out(404, b"", "text/html"))(j, emp, fil)
    def versao(self, j, e, f): self.out(200, {"versao": "1.0.0", "banco": "POSTGRES", "empresa": e, "filial": f})
    def tabelas(self, j, e, f):
        t = [{"alias": "CC2", "nome": "CC2990", "descricao": "Municípios"}, {"alias": "SA2", "nome": "SA2990", "descricao": "Fornecedores"}]
        self.out(200, {"tabelas": [x for x in t if j["busca"].lower() in json.dumps(x, ensure_ascii=False).lower()], "temMais": False})
    def estrutura(self, j, e, f):
        if j["alias"] != "CC2": return self.out(404, {"code": 404, "message": f"Tabela {j['alias']} não encontrada no dicionário."})
        c = lambda n, t, v=False: {"nome": n, "titulo": t, "descricao": t, "tipo": "C", "tamanho": 5, "decimais": 0, "virtual": v}
        self.out(200, {"alias": "CC2", "nome": "CC2990", "descricao": "Municípios", "campos": [c("CC2_FILIAL", "Filial"), c("CC2_EST", "Estado"), c("CC2_CODMUN", "Código"), c("CC2_DESC", "Virtual", True)],
                       "indices": [{"ordem": "1", "chave": "CC2_FILIAL+CC2_EST+CC2_CODMUN", "descricao": "Estado"}]})
    def executar(self, j, e, f):
        sql = j["sql"]
        if "NAO_EXISTE" in sql: return self.out(400, {"code": 400, "message": DUMP, "detail": "pilha", "sqlExecutado": sql})
        if "OCUPADO" in sql: return self.out(503, b"", "text/html")
        if "LENTO" in sql: time.sleep(8)
        if "DERRUBA" in sql: S["valido"] = "outro"
        col = lambda n, t, ti, d=0: {"nome": n, "titulo": ti, "tipo": t, "tamanho": 10, "decimais": d}
        rows = [[i, "Ação", "20261225" if i % 2 else "", i + 0.5, i % 2 == 0] for i in range(1, 1201)]
        p, l = j["pular"], j["limite"]
        self.out(200, {"colunas": [col("N", "N", "N", 8), col("TXT", "C", "Descrição"), col("DT", "D", "Emissão"), col("VL", "N", "Valor", 2), col("OK", "L", "Ativo")],
                       "linhas": rows[p:p + l], "temMais": p + l < len(rows), "ms": 5, "sqlExecutado": sql.replace("%xfilial:CC2%", f"'{f}'")})

s = ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 0), H); s.daemon_threads = True
print(s.server_port, flush=True); s.serve_forever()
