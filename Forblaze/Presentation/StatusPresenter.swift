import AppKit
import SwiftUI
import ForblazeCore
import ForblazeApplication
@MainActor final class StatusPresenter:NSObject {
    var onSettings:(()->Void)?
    var onRefresh:(()->Void)?
    var onPermission:((PermissionKind)->Void)?
    var onQuit:(()->Void)?
    private let item=NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
    private let panel:StatusPanelController
    private let blaze:BlazeOverlayController
    private let model:DictationViewModel
    private let voice: VoiceSession
    private let settings: SettingsCoordinator
    init(model:DictationViewModel,voice:VoiceSession,settings:SettingsCoordinator,positionStore:any PanelPositionStore) {
        self.voice = voice
        self.settings = settings
        self.model=model
        panel=StatusPanelController(model:model,store:positionStore)
        blaze=BlazeOverlayController(model:model,anchor:panel.panel)
        super.init()
        refresh()
    }
    func refresh() {
        let menu=NSMenu()
        let title = voice.phase == .idle ? model.title : voice.statusTitle
        let status=NSMenuItem(title:title,action:nil,keyEquivalent:"");status.isEnabled=false;menu.addItem(status)
        menu.addItem(.separator())
        let binding = settings.current?.binding
        let key = SettingsViewModel.keyName(binding)
        let shortcuts = binding?.supportsModeShortcuts == true
        add("Dictation　音声入力　" + key, #selector(dictate), to: menu)
        add("Voice　" + (voice.phase == .recording ? "録音を終了" : "音声を作成") + (shortcuts ? "　⇧" + key : ""), #selector(record), to: menu)
        add("Speak　" + (voice.isSpeak ? "読み上げを停止" : "選択範囲を読み上げ") + (shortcuts ? "　⌥" + key : ""), #selector(readSelection), to: menu)
        menu.addItem(.separator())
        add("設定…",#selector(openSettings),to:menu)
        add("状態を再確認",#selector(checkStatus),to:menu)
        let permissions=NSMenu()
        for (index,kind) in PermissionKind.allCases.enumerated() {
            guard model.availability.requiredPermissions.contains(kind) else {continue}
            let labels=["入力監視","アクセシビリティ","マイク","音声認識"]
            let status=model.availability.permissions[kind] == .granted ? "許可済み" : "許可を確認"
            let entry=NSMenuItem(title:labels[index]+"："+status,action:#selector(permission(_:)),keyEquivalent:"")
            entry.tag=index;entry.target=self;permissions.addItem(entry)
        }
        let entry=NSMenuItem(title:"権限",action:nil,keyEquivalent:"");entry.submenu=permissions;menu.addItem(entry)
        menu.addItem(NSMenuItem(title:"日本語モデル："+model.availability.model.rawValue,action:nil,keyEquivalent:""))
        menu.addItem(.separator());add("終了",#selector(quit),to:menu)
        item.menu=menu
        let showNotice = !voice.hasContent && (model.errorText != nil || model.showsRecoveryCopy)
        panel.update(size:NSSize(width:model.panelWidth+32,height:model.panelHeight+32),visible:model.state.phase != .idle || showNotice)
        blaze.refresh()
        item.button?.image=StatusBarIcon.image(for:model.state)
        item.button?.toolTip="forblaze："+title
        item.button?.setAccessibilityLabel("forblaze："+title)
    }
    func containsPanel(at point:CGPoint) -> Bool {panel.containsPointer(at:point)}
    func stopEffects() {blaze.hide()}
    func shutdown() {blaze.shutdown(permanently:true)}
    private func add(_ title:String,_ action:Selector,to menu:NSMenu) {
        let item=NSMenuItem(title:title,action:action,keyEquivalent:"");item.target=self;menu.addItem(item)
    }
    @objc private func dictate() {
        guard !settings.capturing else { return }
        model.toggle()
    }
    @objc private func record() { voice.toggleVoice() }
    @objc private func readSelection() { voice.toggleSpeak() }
    @objc private func openSettings() {onSettings?()}
    @objc private func checkStatus() {onRefresh?()}
    @objc private func permission(_ item:NSMenuItem) {onPermission?(PermissionKind.allCases[item.tag])}
    @objc private func quit() {onQuit?()}
}
