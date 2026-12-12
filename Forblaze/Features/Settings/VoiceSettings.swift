import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ForblazeApplication

struct VoiceOptions: Codable, Equatable {
    var preset: VoicePreset = .quick
    var reference: URL?
    var undo = true
    var shortenPauses = true
    var reduceNoise = false
    var synthesize = true
}

@MainActor @Observable final class VoiceSettings {
    private static let key = "voice.v1"
    private let defaults: UserDefaults?
    var options: VoiceOptions {
        didSet {
            guard let defaults, let data = try? JSONEncoder().encode(options) else { return }
            defaults.set(data, forKey: Self.key)
        }
    }

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        options = defaults?.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode(VoiceOptions.self, from: $0)
        } ?? VoiceOptions()
    }

    func chooseReference() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.wav]
        panel.title = "声の見本を選択"
        panel.prompt = "この声を使う"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        options.reference = url
        options.preset = .personal
    }
}

struct VoiceSettingsPage: View {
    @Bindable var settings: VoiceSettings

    var body: some View {
        SettingsGroup(title: "Voice と Speak で使う声") {
            SettingsCard {
                SettingsRow(title: "読み上げる声", detail: modelDescription) {
                    Picker("読み上げる声", selection: $settings.options.preset) {
                        ForEach(VoicePreset.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().frame(width: 160)
                }
                if settings.options.preset == .personal || settings.options.reference != nil {
                    Divider().padding(.horizontal, 18)
                    SettingsRow(title: "声の見本", detail: settings.options.reference?.lastPathComponent ?? "自分の声など、使用許可のある120秒以内の WAV を選んでください。") {
                        if settings.options.reference != nil {
                            Button("解除") {
                                settings.options.reference = nil
                                if settings.options.preset == .personal { settings.options.preset = .quick }
                            }.buttonStyle(SettingsActionStyle())
                        }
                        Button("WAV を選択…") { settings.chooseReference() }.buttonStyle(SettingsActionStyle())
                    }
                }
            }
            SettingsNote(text: "必要なモデルは初回に自動で取得します。声の見本はこのMacの元ファイルを参照します。録音と選択した文章は外部に送信しません。")
        }
        SettingsGroup(title: "Voice の録音を仕上げる") {
            SettingsCard {
                SettingsToggleRow(title: "「今のなし」で言い直す", detail: "直前の一文と合図を取り除きます。元の録音も聴き比べられます。", identifier: "voiceUndo", isOn: $settings.options.undo)
                Divider().padding(.horizontal, 18)
                SettingsToggleRow(title: "長い間を短くする", detail: "話していない時間を詰めます。", identifier: "voicePauses", isOn: $settings.options.shortenPauses)
                Divider().padding(.horizontal, 18)
                SettingsToggleRow(title: "雑音を抑える", detail: "RE-USE で環境音や反響を軽減します。初回に約39 MBを取得します。", identifier: "voiceReduceNoise", isOn: $settings.options.reduceNoise)
                Divider().padding(.horizontal, 18)
                SettingsToggleRow(title: "選んだ声に変換する", detail: "録音後、文字起こしから新しい音声を作ります。オフでも元の声で編集できます。", identifier: "voiceResynthesis", isOn: $settings.options.synthesize)
            }
            SettingsNote(text: "Voice の文字起こしには導入済みの speech.cpp 版 Cohere を使います。ない場合は初回に Nano（約493 MB）を取得します。")
        }
    }

    private var modelDescription: String {
        switch settings.options.preset {
        case .quick, .personal: "Irodori-TTS v5-Small-MF（約1.65 GB）"
        default: "Irodori-TTS v5-Small（約1.66 GB）"
        }
    }
}
