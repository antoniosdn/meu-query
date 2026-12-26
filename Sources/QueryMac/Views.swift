import SwiftUI
import QueryCore

/// No SDK 27 o @State é uma macro que só acompanha o Xcode; o apelido usa o property wrapper e compila só com as ferramentas de linha de comando.
typealias LocalState<T> = SwiftUI.State<T>

struct MainView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        NavigationSplitView {
            Sidebar(model: model).navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 440)
        } detail: {
            VStack(spacing: 0) {
                TabBar(model: model)
                Divider()
                if let s = model.sheet {
                    Split {
                        SQLEditor(text: s.sql, handle: model.editor) { model.setSQL($0, for: s.id) }.id(s.id)
                    } bottom: { ResultPane(model: model, sheet: s) }
                }
            }
        }
        .navigationTitle("Meu Query")
        .navigationSubtitle(model.env.map { e in [e.company, e.branch].filter { !$0.isEmpty }.isEmpty ? e.name : "\(e.name) · empresa \(e.company), filial \(e.branch)" } ?? "Sem ambiente")
        .toolbar {
            ToolbarItemGroup {
                if let id = model.sheet?.id, model.running[id] != nil {
                    Button("Cancelar", systemImage: "stop.fill") { model.cancel() }.help("Parar de esperar (⌘.)")
                } else {
                    Button("Executar", systemImage: "play.fill") { model.run() }.help("Executar a seleção ou o comando onde está o cursor (⌘↩)")
                }
                Button("Salvar", systemImage: "square.and.arrow.down") { Task { await model.saveQuery() } }.help("Salvar consulta (⌘S)")
            }
            ToolbarItem {
                Menu(model.env?.name ?? "Sem ambiente") {
                    Picker("Ambiente", selection: $model.data.activeEnv) { ForEach(model.data.envs) { Text($0.name).tag(Optional($0.id)) } }.pickerStyle(.inline).labelsHidden()
                }.help("Ambiente em uso")
            }
            ToolbarItem { Button("Ambientes", systemImage: "slider.horizontal.3") { model.showEnvs = true }.help("Editar ambientes (⌥⌘E)") }
        }
        .sheet(isPresented: $model.showEnvs, onDismiss: { model.envsClosed() }) { EnvsView(model: model) }
        .task { await model.start() }
    }
}

/// Divisão vertical arrastável. O VSplitView não respeita a altura inicial nem lembra a posição.
struct Split<Top: View, Bottom: View>: View {
    @AppStorage("alturaEditor") private var height = 260.0
    @LocalState private var start: Double?
    @ViewBuilder let top: Top
    @ViewBuilder let bottom: Bottom
    var body: some View {
        GeometryReader { g in
            let limit = max(100, g.size.height - 160), h = min(max(height, 100), limit)
            VStack(spacing: 0) {
                top.frame(maxWidth: .infinity).frame(height: h, alignment: .top)
                Divider().frame(maxWidth: .infinity).padding(.vertical, 4).contentShape(Rectangle())
                    .onHover { $0 ? NSCursor.resizeUpDown.push() : NSCursor.pop() }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { d in if start == nil { start = h }; height = min(max((start ?? h) + d.translation.height, 100), limit) }
                        .onEnded { _ in start = nil })
                bottom.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

struct TabBar: View {
    @ObservedObject var model: AppModel
    var body: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(model.data.sheets) { s in
                        let on = s.id == model.data.activeSheet
                        HStack(spacing: 6) {
                            if model.running[s.id] != nil { ProgressView().controlSize(.mini) }
                            Button { model.data.activeSheet = s.id } label: { Text(s.name + (model.isDirty(s) ? " •" : "")).lineLimit(1).frame(maxWidth: 180) }.buttonStyle(.plain)
                            Button { Task { await model.close(s) } } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Fechar \(s.name)")
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(on ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    }
                }.padding(.leading, 8)
            }
            Button("Nova aba", systemImage: "plus") { model.newSheet() }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Nova aba (⌘T)").padding(.trailing, 10)
        }.frame(height: 36)
    }
}

struct Sidebar: View {
    enum Section { case tables, saved, history }
    @ObservedObject var model: AppModel
    @LocalState private var section = Section.tables
    var body: some View {
        VStack(spacing: 0) {
            Picker("Lista", selection: $section) {
                Text("Tabelas").tag(Section.tables); Text("Salvas").tag(Section.saved); Text("Histórico").tag(Section.history)
            }.pickerStyle(.segmented).labelsHidden().padding(8)
            switch section {
            case .tables: TablesList(model: model)
            case .saved: saved
            case .history: history
            }
        }
    }
    @ViewBuilder private var saved: some View {
        if model.data.saved.isEmpty { Empty(text: "Nenhuma consulta salva. Use ⌘S para salvar a aba aberta.") }
        else {
            List(model.data.saved) { q in
                Button { model.openSaved(q) } label: { Label(q.name, systemImage: "doc.text").lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain)
                    .contextMenu {
                        Button("Renomear…") { Task { await model.renameSaved(q) } }
                        Button("Excluir…", role: .destructive) { Task { await model.removeSaved(q) } }
                    }
            }.listStyle(.sidebar)
        }
    }
    @ViewBuilder private var history: some View {
        if model.data.history.isEmpty { Empty(text: "As consultas executadas aparecem aqui.") }
        else {
            List(model.data.history) { h in
                Button { model.openHistory(h) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(h.sql.split(whereSeparator: \.isWhitespace).joined(separator: " ")).font(.system(size: 11, design: .monospaced)).lineLimit(2)
                        Text("\(h.env) · \(h.date.formatted(date: Calendar.current.isDateInToday(h.date) ? .omitted : .numeric, time: .shortened)) · \(h.rows.map { "\($0) linhas" } ?? "erro")")
                            .font(.caption).foregroundStyle(h.rows == nil ? .red : .secondary).lineLimit(1)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).help(h.sql)
                .contextMenu { Button("Limpar histórico") { model.data.history = [] } }
            }.listStyle(.sidebar)
        }
    }
}

struct Empty: View {
    let text: String
    var body: some View { Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(20).frame(maxWidth: .infinity, maxHeight: .infinity) }
}

struct TablesList: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Buscar tabela", text: $model.search).textFieldStyle(.plain).onSubmit { model.searchTables() }
                if !model.search.isEmpty { Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Limpar busca") }
            }.padding(6).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6)).padding(.horizontal, 8).padding(.bottom, 6)
            switch model.tables {
            case .idle: Empty(text: "Escolha um ambiente para ver as tabelas.")
            case .loading: ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let m):
                VStack { Text(m).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled); Button("Tentar de novo") { model.searchTables() } }
                    .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .loaded(let items, let more):
                if items.isEmpty { Empty(text: "Nenhuma tabela encontrada.") }
                else {
                    List(selection: $model.selectedTable) {
                        ForEach(items) { t in
                            HStack(spacing: 8) {
                                Text(t.alias).font(.system(.callout, design: .monospaced).weight(.semibold))
                                Text(t.title).lineLimit(1).foregroundStyle(.secondary)
                            }.help("\(t.name) · \(t.title)").tag(t.alias)
                        }
                        if more { Text("Mostrando as primeiras \(items.count). Busque para ver outras.").font(.caption).foregroundStyle(.secondary).selectionDisabled() }
                    }
                    .listStyle(.sidebar)
                    .contextMenu(forSelectionType: String.self) { s in
                        if let a = s.first { Button("Montar SELECT") { model.openSelect(a) }; Button("Inserir no editor") { model.editor.insert("%table:\(a)%") } }
                    } primaryAction: { s in if let a = s.first { model.openSelect(a) } }
                }
            }
            if model.selectedTable != nil { Divider(); StructureView(model: model).frame(height: 300) }
        }
    }
}

struct StructureView: View {
    enum Tab { case fields, indexes }
    @ObservedObject var model: AppModel
    @LocalState private var tab = Tab.fields
    @LocalState private var filter = ""
    private func hit(_ f: FieldInfo) -> Bool { filter.isEmpty || [f.name, f.title, f.description].contains { $0.localizedStandardContains(filter) } }
    var body: some View {
        if let s = model.structure {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(s.alias).font(.headline); Text(s.name).font(.caption).foregroundStyle(.secondary); Spacer()
                    Button("Montar SELECT") { model.openSelect(s.alias) }.controlSize(.small)
                }
                Picker("Detalhe", selection: $tab) { Text("Campos (\(s.fields.count))").tag(Tab.fields); Text("Índices (\(s.indexes.count))").tag(Tab.indexes) }.pickerStyle(.segmented).labelsHidden()
                if tab == .fields { TextField("Filtrar campos", text: $filter).textFieldStyle(.roundedBorder).controlSize(.small) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        if tab == .fields {
                            ForEach(s.fields.filter(hit)) { f in
                                HStack(spacing: 6) {
                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(f.name).font(.system(size: 11, design: .monospaced))
                                        Text(f.title + (f.virtual ? " (virtual)" : "")).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Text("\(f.type) \(f.size)\(f.decimals > 0 ? ",\(f.decimals)" : "")").font(.caption2).foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle()).opacity(f.virtual ? 0.55 : 1).help("\(f.description)\nClique duas vezes para inserir no editor")
                                .onTapGesture(count: 2) { model.editor.insert(f.name) }
                                .contextMenu { Button("Inserir no editor") { model.editor.insert(f.name) } }
                            }
                        } else {
                            ForEach(s.indexes) { i in
                                VStack(alignment: .leading, spacing: 0) {
                                    Text("\(i.order) · \(i.description)").font(.caption)
                                    Text(i.key).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }.padding(8)
        } else if let e = model.structureError { Empty(text: e) }
        else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
    }
}

struct ResultPane: View {
    @ObservedObject var model: AppModel
    let sheet: Sheet
    @AppStorage("titulos") private var titles = false
    @LocalState private var showSQL = false
    var body: some View {
        let running = model.running[sheet.id] != nil
        switch model.outcomes[sheet.id] {
        case .ok(let r):
            VStack(spacing: 0) {
                if let w = r.warning { Label(w, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.bottom, 6) }
                if r.columns.isEmpty { Empty(text: "A consulta não devolveu nenhuma coluna.") }
                else { ResultGrid(shown: r, titles: titles).id(sheet.id).opacity(running ? 0.5 : 1) }
                Divider()
                HStack(spacing: 12) {
                    Text("\(r.rows.count)\(r.hasMore ? "+" : "") linha\(r.rows.count == 1 ? "" : "s") · \(r.columns.count) coluna\(r.columns.count == 1 ? "" : "s") · \(r.ms) ms · \(r.env.name)").foregroundStyle(.secondary)
                    if r.hasMore { Button("Carregar mais \(AppModel.page)") { model.loadMore() }.disabled(running).help("Refaz a consulta e traz as próximas linhas (⌘L). Use ORDER BY para não repetir nem pular.") }
                    if let e = r.moreError { Text(e).foregroundStyle(.red).lineLimit(1).help(e) }
                    Spacer()
                    if running { ProgressView().controlSize(.small) }
                    Toggle("Títulos do dicionário", isOn: $titles).toggleStyle(.checkbox)
                    Button("SQL executado") { showSQL = true }.popover(isPresented: $showSQL) { Detail(text: r.executedSQL) }
                    Button("Exportar CSV…") { model.exportCSV() }
                }.font(.callout).controlSize(.small).padding(.horizontal, 10).padding(.vertical, 6)
            }
        case .failed(let e):
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Label("A consulta não foi concluída", systemImage: "xmark.octagon.fill").foregroundStyle(.red).font(.headline)
                    Text(e.message).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    if let d = e.detail, !d.isEmpty { DisclosureGroup("Detalhes") { Text(d).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) } }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }.overlay { if running { ProgressView() } }
        case nil:
            if running { ProgressView("Executando…").frame(maxWidth: .infinity, maxHeight: .infinity) }
            else { Empty(text: "⌘↩ executa a seleção ou o comando onde está o cursor.\n\nAceita %table:SA1%, %xfilial:SA1% e %notDel%.") }
        }
    }
}

struct Detail: View {
    let text: String
    var body: some View {
        VStack(alignment: .trailing) {
            ScrollView { Text(text).font(.system(.callout, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            Button("Copiar") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
        }.padding(12).frame(width: 520, height: 240)
    }
}

struct EnvsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @LocalState private var selected: UUID?
    @LocalState private var testing = false
    @LocalState private var result: (ok: Bool, text: String)?
    private var index: Int? { model.data.envs.firstIndex { $0.id == selected } }
    /// Acesso por id: o ambiente pode ser excluído com um campo ainda em edição.
    private func bind<T>(_ e: Env, _ k: WritableKeyPath<Env, T>) -> Binding<T> {
        Binding(get: { (model.data.envs.first { $0.id == e.id } ?? e)[keyPath: k] },
                set: { v in if let i = model.data.envs.firstIndex(where: { $0.id == e.id }) { model.data.envs[i][keyPath: k] = v; result = nil } })
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    List(model.data.envs, selection: $selected) { Text($0.name.isEmpty ? "Sem nome" : $0.name).tag($0.id) }
                    HStack {
                        Button("Adicionar", systemImage: "plus") { selected = model.addEnv() }
                        Button("Excluir", systemImage: "minus") { if let i = index { let e = model.data.envs[i]; Task { await model.removeEnv(e); selected = model.data.envs.first?.id } } }.disabled(index == nil)
                        Spacer()
                    }.labelStyle(.iconOnly).buttonStyle(.borderless).padding(8)
                }.frame(width: 180)
                Divider()
                if let i = index { form(model.data.envs[i]) }
                else { Empty(text: "Adicione um ambiente para começar.\n\nPelo REST, o fonte meuquery.tlpp precisa estar compilado no Protheus. Direto no banco, basta o acesso ao SQL Server ou ao PostgreSQL.") }
            }
            Divider()
            HStack { Spacer(); Button("Concluir") { dismiss() }.keyboardShortcut(.defaultAction) }.padding(12)
        }
        .frame(width: 680, height: 520)
        .onAppear { selected = model.data.activeEnv ?? model.data.envs.first?.id }
        .onChange(of: selected) { result = nil }
    }
    private func form(_ e: Env) -> some View {
        Form {
            TextField("Nome", text: bind(e, \.name))
            Picker("Tipo de conexão", selection: bind(e, \.kind)) { Text("REST do Protheus").tag(ConnectionKind.rest); Text("SQL Server").tag(ConnectionKind.sqlServer); Text("PostgreSQL").tag(ConnectionKind.postgres) }
            if e.kind.isDatabase {
                TextField("Servidor", text: bind(e, \.host), prompt: Text(e.kind == .sqlServer ? "servidor ou servidor\\instância" : "servidor"))
                TextField("Porta", text: bind(e, \.port), prompt: Text(e.kind == .sqlServer ? "1433, ou vazia com instância" : "5432"))
                TextField("Banco", text: bind(e, \.database), prompt: Text("protheus"))
            } else {
                TextField("URL base", text: bind(e, \.baseUrl), prompt: Text("http://servidor:8081/rest"))
                Picker("Autenticação", selection: bind(e, \.auth)) { Text("Usuário e senha (Basic)").tag(AuthKind.basic); Text("Token do Protheus").tag(AuthKind.token) }
            }
            TextField("Usuário", text: bind(e, \.user))
            SecureField("Senha", text: bind(e, \.password))
            TextField("Empresa", text: bind(e, \.company), prompt: Text("99"))
            TextField("Filial", text: bind(e, \.branch), prompt: Text("01"))
            Toggle("Aceitar certificado inválido", isOn: bind(e, \.allowInvalidCert))
            HStack {
                Button("Testar conexão") {
                    testing = true; result = nil
                    let id = e.id
                    Task {
                        let r = await model.test(e); testing = false
                        guard id == selected else { return }
                        switch r {
                        case .success(let i): result = (true, "Conectado: \(i.database), empresa \(i.company), filial \(i.branch), \(e.kind.isDatabase ? "" : "fonte ")\(i.version)")
                        case .failure(let x): result = (false, x.message)
                        }
                    }
                }.disabled(testing)
                if testing { ProgressView().controlSize(.small) }
                if let r = result { Label(r.text, systemImage: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill").foregroundStyle(r.ok ? .green : .red).font(.callout).textSelection(.enabled) }
            }
        }.formStyle(.grouped)
    }
}
