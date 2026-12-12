import Foundation
import Testing
import CoreGraphics
import ForblazeCore
@testable import ForblazeMacOS
@MainActor struct TriggerMonitorTests {
    private func finishQueuedCommands() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test func doesNotOpenMicrophoneInsideEventTapOrAfterDisable() async throws {
        let monitor = CGEventTriggerMonitor()
        try monitor.apply(.defaultBinding, revision: .init(1))
        var started = false
        monitor.onVoice = { _ in started = true }
        #expect(monitor.process(.init(.down, modifiers: CGEventFlags.maskShift.rawValue)) == .voice)
        #expect(!started)
        monitor.disable()
        await finishQueuedCommands()
        #expect(!started)
    }

    @Test func defaultRecordingKeyIsF17AndShortcutsDoNotInterruptDictation() async throws {
        let monitor = CGEventTriggerMonitor()
        try monitor.apply(.defaultBinding, revision: .init(1))
        var interruptions = 0
        var calls: [KeyDecision] = []
        monitor.onManualInput = { interruptions += 1 }
        monitor.onToggle = { _ in calls.append(.toggle) }
        monitor.onVoice = { _ in calls.append(.voice) }
        monitor.onSpeak = { _ in calls.append(.speak) }
        #expect(TriggerBinding.defaultBinding.keyCode == 64)
        for flags: CGEventFlags in [.maskShift, .maskAlternate] {
            #expect(monitor.process(.init(.down, 64, modifiers: flags.rawValue)) != .pass)
            #expect(monitor.process(.init(.down, 64, isRepeat: true)) == .consume)
            #expect(monitor.process(.init(.up, 64)) == .consume)
        }
        await finishQueuedCommands()
        #expect(monitor.process(.init(.down, 64)) == .toggle)
        #expect(monitor.process(.init(.up, 64)) == .consume)
        #expect(interruptions == 0)
        #expect(calls == [.voice, .speak, .toggle])
        #expect(monitor.process(.init(.down, 100)) == .pass)
    }

    @Test func shortcutsFollowSavedFunctionKeysAndOnlyDispatchForMatchingLiveEvents() async throws {
        let monitor = CGEventTriggerMonitor()
        let revision = BindingRevision(4)
        try monitor.apply(.init(keyCode: 100), revision: revision)
        var calls: [BindingRevision] = []
        monitor.onSpeak = { calls.append($0) }
        monitor.onVoice = { calls.append($0) }
        let option = CGEventFlags.maskAlternate.rawValue
        let input = KeyInput(.down, 100, modifiers: option, revision: revision)
        #expect(monitor.process(input, marker: InjectionMarker.value) == .pass)
        #expect(monitor.keysReleased)
        monitor.setEnabled(false)
        #expect(monitor.process(input) == .pass)
        monitor.setEnabled(true)
        #expect(monitor.process(.init(.down, 100, modifiers: option, isRepeat: true, revision: revision)) == .pass)
        #expect(monitor.process(.init(.up, 100)) == .pass)
        #expect(monitor.process(.init(.down, 100, modifiers: option)) == .pass)
        #expect(monitor.process(.init(.up, 100)) == .pass)
        for flags: CGEventFlags in [.maskControl, .maskCommand, [.maskAlternate, .maskShift],
                                    [.maskShift, .maskCommand], [.maskAlternate, .maskSecondaryFn]] {
            #expect(monitor.process(.init(.down, 100, modifiers: flags.rawValue, revision: revision)) == .pass)
            #expect(monitor.process(.init(.up, 100)) == .pass)
        }
        #expect(monitor.process(input) == .speak)
        await finishQueuedCommands()
        monitor.setEnabled(false)
        #expect(monitor.process(.init(.up, 100)) == .consume)
        #expect(calls == [revision])
    }

    @Test func shortcutsPreserveNavigationAndSelection() throws {
        let monitor = CGEventTriggerMonitor()
        for key: UInt16 in [53, 71, 114, 115, 116, 119, 121] {
            let binding = TriggerBinding(keyCode: key)
            #expect(!binding.supportsModeShortcuts)
            try monitor.apply(binding, revision: .init(1))
            for flags: CGEventFlags in [.maskShift, .maskAlternate] {
                #expect(monitor.process(.init(.down, key, modifiers: flags.rawValue)) == .pass)
                #expect(monitor.process(.init(.up, key)) == .pass)
            }
            #expect(monitor.process(.init(.down, key)) == .toggle)
            #expect(monitor.process(.init(.up, key)) == .consume)
        }
    }

    @Test func routesWithoutCreatingTap() throws {
        let m=CGEventTriggerMonitor();try m.apply(.defaultBinding,revision:.init(1))
        var toggles=0, keys=0, disabled=0
        m.onToggle={_ in toggles+=1};m.onKeyInput={_ in keys+=1};m.onDisabled={disabled+=1}
        #expect(m.process(.init(.down)) == .toggle)
        #expect(!m.keysReleased && toggles == 1)
        #expect(m.process(.init(.down,isRepeat:true)) == .consume)
        #expect(m.process(.init(.up)) == .consume && m.keysReleased)
        m.setEnabled(false)
        #expect(m.process(.init(.down)) == .pass && toggles == 1)
        #expect(m.process(.init(.up)) == .pass)
        #expect(m.process(.init(.down,36,modifiers:1)) == .pass)
        #expect(keys > 0)
        m.disable();#expect(disabled == 1 && m.keysReleased)
        #expect(m.process(.init(.down)) == .pass)
    }
}
