import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ForblazeApplication

@MainActor extension VoiceSession {
    var statusTitle: String {
        switch phase {
        case .idle: tracks.isEmpty ? "音声のお知らせ" : "録音を確認"
        case .recording: "Voice　録音中"
        case .editing: "録音を編集中"
        case .creating: "声を変換中"
        case .previewing: "プレビュー再生中"
        case .selecting: "選択範囲を取得中"
        case .reading: "読み上げを準備中"
        case .speaking: "Speak　読み上げ中"
        }
    }

    var showsResults: Bool {
        !tracks.isEmpty && (phase == .idle || phase == .previewing)
    }
}

/// 表示時には他アプリの選択を維持し、パネルをクリックした時だけ原稿を編集できる。
@MainActor final class VoicePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor final class VoicePanelController {
    private let panel: NSPanel
    private let session: VoiceSession
    private var positioned = false

    init(session: VoiceSession) {
        self.session = session
        panel = VoicePanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                        backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.contentView = NSHostingView(rootView: VoicePanelView(session: session))
        panel.setAccessibilityLabel("forblaze 音声")
    }

    func refresh(hidden: Bool) {
        guard !hidden, session.hasContent else { panel.orderOut(nil); return }
        if session.showsResults { TextEditingMenu.installIfNeeded() }
        let size = NSSize(width: session.showsResults ? 460 : 380, height: session.showsResults ? 334 : 132)
        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        var anchor = NSPoint(x: panel.frame.maxX, y: panel.frame.minY)
        if !positioned {
            anchor = NSPoint(x: visible.maxX - 24, y: visible.minY + 24)
            positioned = true
        }
        let x = max(visible.minX, min(anchor.x, visible.maxX) - size.width)
        let y = max(visible.minY, min(anchor.y, visible.maxY - size.height))
        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: true)
        panel.orderFrontRegardless()
    }
}

@MainActor struct VoicePanelView: View {
    @Bindable var session: VoiceSession
    @State private var saveError: String?
    @State private var confirmDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: session.isSpeak ? "speaker.wave.2.fill" : "waveform")
                    .font(.title3).foregroundStyle(SettingsStyle.accent)
                Text(session.statusTitle).font(.headline)
                Spacer()
                if session.phase == .recording {
                    Text(session.startedAt, style: .timer).monospacedDigit().fixedSize()
                } else if session.phase == .idle {
                    Button {
                        if session.tracks.isEmpty { session.dismiss() } else { confirmDiscard = true }
                    } label: { Image(systemName: "xmark.circle.fill").font(.title3) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("閉じる")
                }
            }
            if session.showsResults {
                result
            } else {
                activity
            }
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.12)) }
        .tint(SettingsStyle.accent)
        .alert("録音を閉じますか？", isPresented: $confirmDiscard) {
            Button("閉じる", role: .destructive) { session.dismiss() }
            Button("キャンセル", role: .cancel) {}
        } message: { Text("保存していない音声は削除されます。") }
        .alert("保存できませんでした", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("閉じる") { saveError = nil }
        } message: { Text(saveError ?? "") }
    }

    @ViewBuilder private var activity: some View {
        if session.phase == .idle {
            Text(session.message ?? "").font(.callout).fixedSize(horizontal: false, vertical: true)
        } else if session.phase == .recording {
            Text(session.settings.options.undo ? "「今のなし」で直前の一文を取り消せます。" : "録音を終了すると、音声を編集します。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Text("最長10分").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("録音を終了") { session.toggleVoice() }.buttonStyle(.borderedProminent)
            }
        } else {
            HStack {
                ProgressView().controlSize(.small)
                Text(session.phase == .speaking ? "選択した文章を読み上げています。" : "初回はモデルの取得に時間がかかります。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(session.phase == .speaking ? "停止" : "キャンセル") { session.stop() }
            }
        }
    }

    @ViewBuilder private var result: some View {
        @Bindable var settings = session.settings
        let playing = session.phase == .previewing
        Picker("聴き比べ", selection: $session.track) {
            ForEach(VoiceSession.Track.allCases.filter { session.tracks[$0] != nil }, id: \.self) { track in
                Text(track.rawValue).tag(track)
            }
        }.labelsHidden().pickerStyle(.segmented).disabled(playing)
        if !session.text.isEmpty || session.tracks[.edited] != nil {
            TextEditor(text: $session.text)
                .font(.body).scrollContentBackground(.hidden).padding(7)
                .background(.background, in: RoundedRectangle(cornerRadius: 9))
                .accessibilityLabel("声の変換に使う原稿")
            HStack {
                Picker("声", selection: $settings.options.preset) {
                    ForEach(VoicePreset.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden().frame(width: 170)
                Spacer()
                Button("原稿から再生成") {
                    if session.settings.options.preset == .personal && session.settings.options.reference == nil {
                        session.settings.chooseReference()
                        guard session.settings.options.reference != nil else { return }
                    }
                    session.regenerate()
                }.disabled(playing || session.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } else {
            Spacer()
            Button("もう一度編集する") { session.process() }.disabled(playing)
        }
        Text(session.message ?? resultHint)
            .font(.callout).foregroundStyle(session.message == nil ? Color.secondary : Color.primary)
            .lineLimit(3).fixedSize(horizontal: false, vertical: true)
        if let file = session.tracks[session.track] {
            HStack {
                Button { session.preview() } label: {
                    Label(playing ? "停止" : "再生", systemImage: playing ? "stop.fill" : "play.fill")
                }
                Spacer()
                Label("WAV をドラッグ", systemImage: "arrow.up.right.square")
                    .font(.callout).foregroundStyle(.secondary).padding(.vertical, 6)
                    .onDrag { NSItemProvider(object: file as NSURL) }
                Button("保存…") { save(file) }.buttonStyle(.borderedProminent)
            }
        }
    }

    private var resultHint: String {
        if session.tracks[.edited] == nil { return "元の録音を保存するか、編集をやり直せます。" }
        if session.undoCount > 0 { return "「今のなし」で \(session.undoCount) か所を取り消しました。" }
        return "原稿を修正して、別の声でも作り直せます。"
    }

    private func save(_ file: URL) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.nameFieldStringValue = "forblaze-" + session.track.rawValue + ".wav"
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            do {
                try Data(contentsOf: file, options: .mappedIfSafe).write(to: destination, options: .atomic)
            } catch { saveError = error.localizedDescription }
        }
    }
}
