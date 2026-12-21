import AppKit
import SwiftUI
import ForblazeApplication

@MainActor final class CorrectionProposalController {
    let panel = RecordingPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
    private var timeout: Task<Void, Never>?

    init() {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.acceptsContentClick = { _ in true }
    }

    func show(_ candidate: CorrectionCandidate, duration: Duration = .seconds(8),
              action: @escaping (DictionaryEditorModel.LearningAction) -> Void) {
        let view = CorrectionProposal(candidate: candidate) { [weak self] choice in
            self?.hide()
            if let choice { action(choice) }
        }
        present(ProposalHost(rootView: view), duration: duration)
    }

    func showError(_ message: String) {
        let view = Label(message, systemImage: "exclamationmark.triangle")
            .font(.callout).fixedSize(horizontal: false, vertical: true)
            .padding(18).frame(width: 348)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        present(NSHostingView(rootView: view), duration: .seconds(5))
    }

    private func present(_ hosting: NSView, duration: Duration) {
        hide()
        panel.contentView = hosting
        let size = hosting.fittingSize
        let origin = StatusPanelPlacement.origin(preferred: nil, size: size,
            screens: NSScreen.screens.map(\.visibleFrame), defaultScreen: NSScreen.main?.visibleFrame)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            self?.hide()
        }
    }

    func hide() {
        timeout?.cancel()
        timeout = nil
        panel.orderOut(nil)
        panel.contentView = nil
    }
}

private final class ProposalHost: NSHostingView<CorrectionProposal> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct CorrectionProposal: View {
    let candidate: CorrectionCandidate
    let choose: (DictionaryEditorModel.LearningAction?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("個人辞書に追加しますか？", systemImage: "text.book.closed")
                    .font(.headline)
                Spacer()
                Button { choose(nil) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("閉じる")
            }
            HStack(spacing: 12) {
                Text(candidate.rule.source)
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                Text(candidate.rule.replacement).fontWeight(.semibold)
            }.font(.system(size: 16)).fixedSize(horizontal: false, vertical: true)
            Text("別の録音で同じ修正が\(candidate.count)回ありました。")
                .font(.subheadline).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("30日間見送る") { choose(.dismiss(candidate.rule)) }
                    .buttonStyle(SettingsActionStyle())
                Button("追加する") { choose(.accept(candidate.rule)) }
                    .buttonStyle(SettingsActionStyle(prominent: true))
            }
        }
        .padding(18).frame(width: 348)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.12)) }
    }
}
