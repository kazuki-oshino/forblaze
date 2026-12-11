import Foundation
import ForblazeCore
import ForblazeApplication

enum LocalizedReplacementOutcome:Equatable,Sendable {
    case unavailable,applied,stopped(issued:Bool)
}
struct LocalizedReplacementReport:Sendable {
    let outcome:LocalizedReplacementOutcome
    let diagnostic:LocalizedEditDiagnostic
    init(_ outcome:LocalizedReplacementOutcome,diagnostic:LocalizedEditDiagnostic?=nil) {
        self.outcome=outcome
        if let diagnostic {self.diagnostic=diagnostic;return}
        switch outcome {
        case .unavailable:self.diagnostic = .init(stage:.validation,reason:.unsupported,fallbackAllowed:true)
        case .applied:self.diagnostic = .init(stage:.finished,reason:.none,issued:true)
        case .stopped(let issued):self.diagnostic = .init(stage:.validation,reason:.cancelled,issued:issued)
        }
    }
}
@MainActor protocol LocalizedTextReplacing:AnyObject {
    func replace(_ change:LocalizedTextReplacement,context:InjectionContext,
                 permit:@escaping @MainActor ()->Bool,
                 emit:@escaping @MainActor () -> Bool) async -> LocalizedReplacementOutcome
    func replaceReporting(_ change:LocalizedTextReplacement,context:InjectionContext,
                          permit:@escaping @MainActor ()->Bool,
                          emit:@escaping @MainActor () -> Bool) async -> LocalizedReplacementReport
}
extension LocalizedTextReplacing {
    func replaceReporting(_ change:LocalizedTextReplacement,context:InjectionContext,permit:@escaping @MainActor ()->Bool,
                          emit:@escaping @MainActor () -> Bool) async -> LocalizedReplacementReport {
        .init(await replace(change,context:context,permit:permit,emit:emit))
    }
}
struct AccessibleTextState:Equatable,Sendable {
    let value:String
    let selection:NSRange
    let selectedText:String
    /// 照合は正規化による一致ではなくUTF-16の完全一致にする。
    func matches(_ other:Self)->Bool {
        selection==other.selection && value.utf16.elementsEqual(other.value.utf16) && selectedText.utf16.elementsEqual(other.selectedText.utf16)
    }
}
struct OrdinaryEditProgress {
    let original:AccessibleTextState?
    let deleted:Int
    let inserted:String

    var expectedState:AccessibleTextState? {
        guard let original,let selection=Range(original.selection,in:original.value) else {return nil}
        let prefix=original.value[..<selection.lowerBound]
        let prefixDeletions=max(0,deleted-(selection.isEmpty ? 0:1))
        guard prefixDeletions<=prefix.count else {return nil}
        let beforeCaret=String(prefix.dropLast(prefixDeletions))+inserted
        return .init(value:beforeCaret+original.value[selection.upperBound...],
                     selection:NSRange(location:beforeCaret.utf16.count,length:0),selectedText:"")
    }
}
struct LocalizedTextPlan:Sendable {
    static let maximumUTF16=32_768
    let original:AccessibleTextState
    let selected:AccessibleTextState
    let replaced:AccessibleTextState
    let restored:AccessibleTextState
    init(change:LocalizedTextReplacement,state:AccessibleTextState) throws(LocalizedEditDiagnostic.Reason) {
        if let bounds = change.dictationBounds {
            try self.init(dictation: change, bounds: bounds, state: state)
            return
        }
        guard let plan = Self(tail: change, state: state) else { throw .textMismatch }
        self = plan
    }
    private init(dictation change: LocalizedTextReplacement, bounds: DictationTextBounds, state: AccessibleTextState) throws(LocalizedEditDiagnostic.Reason) {
        let units = state.value.utf16
        let start = bounds.before.utf16.count
        let end = units.count - bounds.after.utf16.count
        guard start <= end else { throw .dictationBoundsOverlap }
        guard units.count <= Self.maximumUTF16 else { throw .dictationInputTooLong }
        guard units.starts(with: bounds.before.utf16) else { throw .dictationPrefixMismatch }
        guard units.suffix(bounds.after.utf16.count).elementsEqual(bounds.after.utf16) else { throw .dictationSuffixMismatch }
        guard let region = Range(NSRange(location: start, length: end - start), in: state.value) else { throw .dictationRangeInvalid }
        guard let caret = Range(state.selection, in: state.value) else { throw .dictationSelectionInvalid }
        // 確定待ちに送信などで暫定文が消えた入力欄には再挿入しない。
        guard !state.value.isEmpty || change.expectedTail.isEmpty else { throw .textMismatch }
        let value = state.value.replacingCharacters(in: region, with: change.replacement)
        guard value.utf16.count <= Self.maximumUTF16 else { throw .dictationReplacementTooLong }
        let replacementEnd = start + change.replacement.utf16.count
        func mapped(_ index: String.Index) -> Int {
            if index < region.lowerBound { return index.utf16Offset(in: state.value) }
            if index >= region.upperBound { return index.utf16Offset(in: state.value) + replacementEnd - end }
            let offset = state.value.distance(from: region.lowerBound, to: index)
            return start + change.replacement.prefix(offset).utf16.count
        }
        let lower = mapped(caret.lowerBound), upper = mapped(caret.upperBound)
        let restoredRange = NSRange(location: lower, length: upper - lower)
        guard let restoredSelection = Range(restoredRange, in: value) else { throw .dictationRestoredSelectionInvalid }
        original = state
        selected = .init(value: state.value, selection: NSRange(region, in: state.value), selectedText: String(state.value[region]))
        replaced = .init(value: value, selection: NSRange(location: replacementEnd, length: 0), selectedText: "")
        restored = .init(value: value, selection: restoredRange, selectedText: String(value[restoredSelection]))
    }
    private init?(tail change: LocalizedTextReplacement, state: AccessibleTextState) {
        let text=state.value as NSString,expected=change.expectedTail as NSString,suffix=change.preservedSuffix as NSString
        if let caret = change.expectedCaretUTF16 {
            guard state.selection.location == caret else { return nil }
        } else {
            guard suffix.length > 0, change.replacement.utf16.count <= 16 else { return nil }
        }
        guard text.length<=Self.maximumUTF16,state.selection.length==0,state.selectedText.isEmpty,
              state.selection.location>=expected.length,state.selection.location<=text.length,
              expected.length>=suffix.length,
              change.expectedTail.utf16.suffix(suffix.length).elementsEqual(change.preservedSuffix.utf16) else {return nil}
        let tailRange=NSRange(location:state.selection.location-expected.length,length:expected.length)
        guard text.substring(with:tailRange).utf16.elementsEqual(change.expectedTail.utf16) else {return nil}
        let selection=NSRange(location:tailRange.location,length:expected.length-suffix.length)
        var boundaries:Set<Int>=[0],offset=0
        for character in state.value {offset += String(character).utf16.count;boundaries.insert(offset)}
        guard boundaries.contains(selection.location),boundaries.contains(NSMaxRange(selection)),boundaries.contains(state.selection.location) else {return nil}
        let oldMiddle=text.substring(with:selection),value=text.replacingCharacters(in:selection,with:change.replacement)
        guard value.utf16.count<=Self.maximumUTF16 else {return nil}
        original=state
        selected = .init(value:state.value,selection:selection,selectedText:oldMiddle)
        replaced = .init(value:value,selection:NSRange(location:selection.location+change.replacement.utf16.count,length:0),selectedText:"")
        restored = .init(value:value,selection:NSRange(location:state.selection.location-selection.length+change.replacement.utf16.count,length:0),selectedText:"")
    }
}
