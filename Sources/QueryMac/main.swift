import SwiftUI
import QueryCore

// Aspas e traços "inteligentes" quebram SQL; desligados só neste app.
for k in ["NSAutomaticQuoteSubstitutionEnabled", "NSAutomaticDashSubstitutionEnabled", "NSAutomaticTextReplacementEnabled", "NSAutomaticSpellingCorrectionEnabled"] {
    UserDefaults.standard.set(false, forKey: k)
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ n: Notification) { model.saveNow() }
}

struct EnvCommands: Commands {
    @ObservedObject var model: AppModel
    var body: some Commands {
        CommandMenu("Ambiente") {
            ForEach(Array(model.data.envs.prefix(9).enumerated()), id: \.element.id) { i, e in
                Toggle(e.name, isOn: Binding(get: { model.data.activeEnv == e.id }, set: { _ in model.data.activeEnv = e.id }))
                    .keyboardShortcut(KeyEquivalent(Character(String(i + 1))))
            }
            Divider()
            Button("Editar ambientes…") { model.showEnvs = true }.keyboardShortcut("e", modifiers: [.command, .option])
        }
    }
}

struct QueryMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Window("Meu Query", id: "principal") { MainView(model: delegate.model).frame(minWidth: 860, minHeight: 560) }
            .defaultSize(width: 1240, height: 800)
            .commands {
                CommandGroup(replacing: .newItem) { Button("Nova aba") { delegate.model.newSheet() }.keyboardShortcut("t") }
                CommandGroup(replacing: .saveItem) {
                    Button("Salvar consulta") { Task { await delegate.model.saveQuery() } }.keyboardShortcut("s")
                    Button("Exportar CSV…") { delegate.model.exportCSV() }.keyboardShortcut("e", modifiers: [.command, .shift])
                    Divider()
                    Button("Fechar aba") { Task { await delegate.model.closeCurrent() } }.keyboardShortcut("w")
                }
                CommandMenu("Consulta") {
                    Button("Executar") { delegate.model.run() }.keyboardShortcut(.return)
                    Button("Cancelar") { delegate.model.cancel() }.keyboardShortcut(".")
                    Button("Carregar mais linhas") { delegate.model.loadMore() }.keyboardShortcut("l")
                }
                EnvCommands(model: delegate.model)
            }
    }
}
QueryMacApp.main()
