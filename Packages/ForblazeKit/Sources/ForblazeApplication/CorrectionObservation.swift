import Foundation
import ForblazeCore

@MainActor final class CorrectionObservation {
    private enum Phase {
        case waitingForInput
        case editing
        case settling(String, since: Duration)
    }

    let context: InjectionContext
    let original: String
    private let bounds: DictationTextBounds
    private let deadline: Duration
    private var phase = Phase.waitingForInput

    init(context: InjectionContext, original: String, bounds: DictationTextBounds, publishedAt: Duration) {
        self.context = context
        self.original = original
        self.bounds = bounds
        deadline = publishedAt + .seconds(15)
    }

    func manualEdit() { phase = .editing }

    func verify(in focus: any FocusService, clock: any SessionClock) async -> Bool {
        guard clock.elapsed < deadline, let field = await focus.dictationBounds(in: context),
              field.selected.isEmpty, field.before.utf16.elementsEqual((bounds.before + original).utf16),
              field.after.utf16.elementsEqual(bounds.after.utf16) else { return false }
        return clock.elapsed < deadline
    }

    func observe(in focus: any FocusService, clock: any SessionClock) async -> String? {
        while !Task.isCancelled, clock.elapsed < deadline {
            do { try await clock.sleep(for: min(.milliseconds(250), deadline - clock.elapsed)) }
            catch { return nil }
            guard !Task.isCancelled, clock.elapsed < deadline,
                  let field = await focus.dictationBounds(in: context),
                  !Task.isCancelled, clock.elapsed < deadline, let text = region(in: field) else { return nil }
            let unchanged = text.utf16.elementsEqual(original.utf16)
            if case .waitingForInput = phase {
                guard unchanged else { return nil }
                continue
            }
            if unchanged || !field.selected.isEmpty {
                phase = .editing
            } else if case let .settling(previous, since) = phase, text.utf16.elementsEqual(previous.utf16) {
                if clock.elapsed - since >= .milliseconds(1500) { return text }
            } else {
                phase = .settling(text, since: clock.elapsed)
            }
        }
        return nil
    }

    private func region(in field: DictationTextBounds) -> String? {
        let start = bounds.before.utf16.count, suffix = bounds.after.utf16.count
        guard field.before.utf16.starts(with: bounds.before.utf16),
              field.after.utf16.suffix(suffix).elementsEqual(bounds.after.utf16) else { return nil }
        let value = field.before + field.selected + field.after
        let length = value.utf16.count - start - suffix
        guard length > 0, let range = Range(NSRange(location: start, length: length), in: value) else { return nil }
        return String(value[range])
    }
}
