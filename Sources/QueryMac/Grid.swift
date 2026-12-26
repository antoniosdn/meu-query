import SwiftUI
import QueryCore

/// Tabela com ⌘C e menu de contexto próprios.
final class ResultTable: NSTableView {
    var onCopy: (() -> Void)?
    @objc func copy(_ sender: Any?) { onCopy?() }
    override func validateUserInterfaceItem(_ i: NSValidatedUserInterfaceItem) -> Bool {
        i.action == #selector(copy(_:)) ? !selectedRowIndexes.isEmpty : super.validateUserInterfaceItem(i)
    }
}

/// Grade do resultado. Usa NSTableView com células desenhadas: a Table do SwiftUI não aceita colunas dinâmicas
/// e uma view por célula fica lenta com as mais de 200 colunas de uma tabela do Protheus.
struct ResultGrid: NSViewRepresentable {
    let shown: Shown
    let titles: Bool

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var shown: Shown, titles: Bool, order: [Int]
        weak var table: ResultTable?
        /// Coluna com o número da linha. O identificador não é numérico: por isso ela fica fora da cópia e da ordenação.
        static let numberID = NSUserInterfaceItemIdentifier("#")
        init(_ g: ResultGrid) { shown = g.shown; titles = g.titles; order = Array(g.shown.rows.indices) }

        func numberOfRows(in t: NSTableView) -> Int { order.count }
        func tableView(_ t: NSTableView, objectValueFor c: NSTableColumn?, row: Int) -> Any? {
            if c?.identifier == Self.numberID { return row < order.count ? String(row + 1) : nil }
            guard let c, let i = Int(c.identifier.rawValue), row < order.count, i < shown.columns.count else { return nil }
            // Uma linha por registro: quebra de linha dentro do texto vira espaço.
            return Format.shown(shown.rows[order[row]][i], shown.columns[i]).replacingOccurrences(of: "\n", with: " ")
        }
        func tableView(_ t: NSTableView, shouldEdit c: NSTableColumn?, row: Int) -> Bool { false }
        /// A coluna de numeração fica sempre em primeiro. Destino -1 é o início do arraste.
        func tableView(_ t: NSTableView, shouldReorderColumn from: Int, toColumn to: Int) -> Bool { from != 0 && to != 0 }
        func tableView(_ t: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) { sort(); t.reloadData() }

        func sort() {
            order = Array(shown.rows.indices)
            guard let s = table?.sortDescriptors.first, let i = s.key.flatMap(Int.init), i < shown.columns.count else { return }
            let r = shown.rows
            // Desempate pela posição original, para a ordem ser sempre a mesma.
            order.sort { a, b in
                if Format.less(r[a][i], r[b][i]) { return s.ascending }
                if Format.less(r[b][i], r[a][i]) { return !s.ascending }
                return a < b
            }
        }
        private func numberColumn() -> NSTableColumn {
            let c = NSTableColumn(identifier: Self.numberID), cell = NSTextFieldCell()
            cell.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); cell.textColor = .secondaryLabelColor; cell.alignment = .right
            c.dataCell = cell; c.title = "#"; c.headerToolTip = "Número da linha"; c.headerCell.alignment = .right
            c.resizingMask = []; c.minWidth = 30; c.width = numberWidth
            return c
        }
        private var numberWidth: CGFloat { CGFloat(max(String(shown.rows.count).count, 2)) * 7.4 + 14 }
        /// "Carregar mais" aumenta a quantidade de dígitos sem recriar as colunas.
        func fitNumberColumn() { table?.tableColumn(withIdentifier: Self.numberID)?.width = numberWidth }
        func buildColumns() {
            guard let t = table else { return }
            t.sortDescriptors = []
            for c in t.tableColumns { t.removeTableColumn(c) }
            if !shown.columns.isEmpty { t.addTableColumn(numberColumn()) }
            for (i, col) in shown.columns.enumerated() {
                let c = NSTableColumn(identifier: .init(String(i))), cell = NSTextFieldCell()
                cell.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular); cell.lineBreakMode = .byTruncatingTail; cell.usesSingleLineMode = true
                cell.alignment = col.type == "N" ? .right : .left
                c.dataCell = cell
                c.title = titles && !col.title.isEmpty ? col.title : col.name
                c.headerToolTip = "\(col.name)\(col.title == col.name ? "" : " · \(col.title)")\nTipo \(col.type), tamanho \(col.size)\(col.decimals > 0 ? ",\(col.decimals)" : "")"
                c.headerCell.alignment = cell.alignment
                c.sortDescriptorPrototype = NSSortDescriptor(key: String(i), ascending: true)
                let longest = shown.rows.prefix(60).map { Format.shown($0[i], col).count }.max() ?? 0
                c.width = min(max(CGFloat(max(longest, 3)) * 7.4 + 14, CGFloat(c.title.count) * 7.4 + 30), 340); c.minWidth = 30
                t.addTableColumn(c)
            }
        }

        // MARK: Cópia
        private func put(_ s: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }
        /// Linhas selecionadas ou, se o clique foi fora da seleção, a linha clicada.
        private func rows() -> [[Cell]] {
            guard let t = table else { return [] }
            let r = t.clickedRow, sel = t.selectedRowIndexes
            return (r >= 0 && !sel.contains(r) ? IndexSet(integer: r) : sel).filter { $0 < order.count }.map { shown.rows[order[$0]] }
        }
        func copySelection() {
            guard let t = table else { return }
            put(Format.tsv(shown.columns, t.selectedRowIndexes.filter { $0 < order.count }.map { shown.rows[order[$0]] }, header: false, titles: titles))
        }
        @objc func copyRows() { put(Format.tsv(shown.columns, rows(), header: false, titles: titles)) }
        @objc func copyWithHeader() { put(Format.tsv(shown.columns, rows(), header: true, titles: titles)) }
        @objc func copyValue(_ i: NSMenuItem) { if let s = i.representedObject as? String { put(s) } }
        func menuNeedsUpdate(_ m: NSMenu) {
            m.removeAllItems()
            guard let t = table, t.clickedRow >= 0, t.clickedRow < order.count else { return }
            func add(_ title: String, _ a: Selector, _ o: Any? = nil) { let i = m.addItem(withTitle: title, action: a, keyEquivalent: ""); i.target = self; i.representedObject = o }
            if t.clickedColumn >= 0, let i = Int(t.tableColumns[t.clickedColumn].identifier.rawValue) {
                add("Copiar valor", #selector(copyValue(_:)), Format.raw(shown.rows[order[t.clickedRow]][i]))
                add("Copiar nome da coluna", #selector(copyValue(_:)), shown.columns[i].name)
                m.addItem(.separator())
            }
            add("Copiar linhas", #selector(copyRows)); add("Copiar linhas com cabeçalho", #selector(copyWithHeader))
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let t = ResultTable(), s = NSScrollView(), c = context.coordinator
        t.dataSource = c; t.delegate = c; c.table = t
        t.usesAlternatingRowBackgroundColors = true; t.allowsMultipleSelection = true; t.allowsColumnReordering = true
        t.columnAutoresizingStyle = .noColumnAutoresizing; t.style = .plain; t.rowHeight = 19
        t.gridStyleMask = .solidVerticalGridLineMask
        t.setAccessibilityLabel("Resultado")
        t.onCopy = { [weak c] in c?.copySelection() }
        let m = NSMenu(); m.delegate = c; t.menu = m
        s.documentView = t; s.hasVerticalScroller = true; s.hasHorizontalScroller = true; s.autohidesScrollers = true
        c.buildColumns(); t.reloadData()
        return s
    }
    func updateNSView(_ s: NSScrollView, context: Context) {
        let c = context.coordinator, new = shown.version != c.shown.version, cols = shown.columns != c.shown.columns || titles != c.titles
        guard new || cols else { return }
        c.shown = shown; c.titles = titles
        if cols { c.buildColumns() }
        c.fitNumberColumn(); c.sort(); c.table?.reloadData()
    }
}
