import Foundation
import Testing
import ForblazeCore
import ForblazeApplication

@MainActor struct ModeSettingsTests {
    @Test func shortcutsFollowRecordingKey() {
        let app = AppComposition(speech: SpeechFake(), clock: ClockFake(), trigger: TriggerFake(), store: StoreFake())
        let settings = SettingsViewModel(session: app.session, settings: app.settings)
        #expect(SettingsViewModel.keyName(settings.current) == "F17")
        #expect(SettingsPage.allCases.map(\.rawValue).contains("output"))
    }
}

extension ModeSettingsTests {
    @Test func voiceSettingsPersistWithoutChangingDictation() throws {
        let suite = "forblaze.voice.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = VoiceSettings(defaults: defaults)
        #expect(prefs.options.preset == .quick && prefs.options.synthesize)
        prefs.options.preset = .personal
        prefs.options.reference = URL(filePath: "/tmp/reference.wav")
        prefs.options.shortenPauses = false
        #expect(VoiceSettings(defaults: defaults).options == prefs.options)
        prefs.options.preset = .calmFast
        let restored = VoiceSettings(defaults: defaults)
        #expect(restored.options.preset == .calmFast)
        #expect(restored.options.reference == URL(filePath: "/tmp/reference.wav"))
        #expect(defaults.object(forKey: "settings.v1") == nil)
    }
}
