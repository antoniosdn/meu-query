# Meu Query

Editor de consultas SQL nativo para Mac, feito para o Protheus. Consulta por dois caminhos, escolhidos em cada ambiente:

- **REST do Protheus**, para quando o acesso direto ao banco não é liberado e abrir o APSDU a cada consulta fica lento
- **Direto no banco**, em SQL Server ou PostgreSQL

É feito em SwiftUI, sem dependências externas. Pelo REST, o servidor precisa de um único fonte TLPP; direto no banco, de nada. **Pensado para ambiente de desenvolvimento e teste.**

## O que faz

- Editor com várias abas e cores para SQL e para as macros do Protheus: `%table:SA1%`, `%xfilial:SA1%` e `%notDel%`
- Executa a seleção ou o comando onde está o cursor (separe os comandos com `;`)
- Resultado em grade, com linhas numeradas, ordenação por coluna, título do dicionário, "carregar mais" e o SQL que foi executado
- Copia linhas para o Excel e exporta CSV
- Lista de tabelas com busca, campos e índices, e montagem do `SELECT` pronto
- Consultas salvas e histórico
- Vários ambientes, cada um com tipo de conexão, login, empresa e filial

Só executa consulta: `SELECT` ou `WITH`. Não altera dados.

## Atalhos

| Atalho | Ação |
|---|---|
| ⌘↩ / ⌘. | Executar / cancelar |
| ⌘L | Carregar mais linhas |
| ⌘T / ⌘W | Nova aba / fechar aba |
| ⌘S | Salvar consulta |
| ⇧⌘E | Exportar CSV |
| ⌘1 a ⌘9 | Trocar de ambiente |
| ⌥⌘E | Editar ambientes |

## Instalar

**No Protheus (só para usar o REST):** compile `protheus/meuquery.tlpp` no ambiente em que o serviço REST roda. O fonte está em Windows-1252. O REST deve exigir autenticação (`Security=1`): sem isso, qualquer pessoa que alcance a porta consulta o banco.

**No Mac:** requer macOS 14 ou superior e as ferramentas de linha de comando da Apple (`xcode-select --install`). Não precisa do Xcode.

```bash
./scripts/gerar-app.sh
```

O app fica em `dist/Meu Query.app`; arraste-o para Aplicativos. A assinatura é local, então ele serve para o Mac em que foi gerado.

**No app:** em Ambiente › Editar ambientes, escolha o tipo de conexão, preencha os dados e use Testar conexão.

| | REST do Protheus | SQL Server | PostgreSQL |
|---|---|---|---|
| Endereço | URL base, normalmente terminada em `/rest` | `servidor` ou `servidor\instância` | `servidor` |
| Porta | na URL | 1433; com instância, pode ficar vazia | 5432 |
| Banco | não se aplica | nome do banco | nome do banco |
| Usuário e senha | os do Protheus | os do banco (não aceita login do Windows) | os do banco |
| Empresa e filial | sim | sim, para as macros e o dicionário | sim, para as macros e o dicionário |

## Segurança

- Direto no banco, use de preferência um usuário só de leitura. No PostgreSQL a consulta roda em transação só de leitura, garantida pelo banco. O SQL Server não tem esse recurso: o app recusa os comandos que gravam e desfaz a transação no fim, mas é proteção contra engano, não barreira de segurança.
- Quem tem login no REST consulta **qualquer tabela**; o fonte não aplica as permissões de acesso do Protheus. Não compile em produção sem avaliar isso.
- Senhas ficam no Keychain. As consultas, as salvas e o histórico ficam em texto puro em `~/Library/Application Support/Meu Query/dados.json`.
- Com `http://`, senha e dados trafegam sem criptografia. No SQL Server a conexão é sempre criptografada. No PostgreSQL, só quando o servidor oferece SSL; sem ele, a senha não vai aberta, mas os dados vão.
- Certificado inválido só é aceito no ambiente em que você liberar.

## Limitações

- Cada busca traz até 5.000 linhas (padrão 500).
- Pelo REST, o Protheus omite do resultado campo memo, coluna com nome repetido e `D_E_L_E_T_` sem apelido. O app avisa quando falta uma coluna pedida pelo nome; com `SELECT *` não há como avisar.
- Pelo REST, `COUNT(*) OVER ()` deu erro nos testes com PostgreSQL, e cancelar libera o app, mas a consulta pode continuar rodando no servidor. Direto no banco, cancelar interrompe a consulta.
- Pelo REST, quando falta uma ordem na sequência de índices da tabela, os índices seguintes aparecem com a letra errada e sem descrição.
- Direto no banco, os títulos e as macros `%table%` e `%xfilial%` dependem de o dicionário (SX2, SX3 e SIX) estar no banco. Sem ele, use o nome físico das tabelas.
- No SQL Server a leitura não espera nem segura bloqueios (`READ UNCOMMITTED`), então pode mostrar dado que ainda não foi confirmado.
- SQL Server 2012 ou superior. Oracle não é atendido.

## Desenvolvimento

O núcleo está em `Sources/QueryCore` e as telas em `Sources/QueryMac`.

```bash
./scripts/testar.sh
```

Os testes sobem um servidor simulado em 127.0.0.1. Para comparar os dois caminhos num ambiente real, `.build/debug/querycheck arquivo.json` roda as mesmas consultas direto no banco e pelo REST; o formato do arquivo está em `Sources/querycheck/Compare.swift`. Para abrir o app com dados separados: `open --env MEUQUERY_DIR=/caminho "dist/Meu Query.app"`.

## Licença

[MIT](LICENSE)
