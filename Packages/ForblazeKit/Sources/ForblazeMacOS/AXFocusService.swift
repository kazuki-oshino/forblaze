import AppKit
import ApplicationServices
import ForblazeCore
import ForblazeApplication
struct FocusReadback:Sendable {
    let text:AccessibleTextState?
}
protocol FocusProbe: Sendable {
    func rexPrompt(for target: TargetID) async -> RexPrompt?
    func read(process: Int32) async -> FocusTarget
    func textState(for target:TargetID, requiringSelectableRange:Bool) async -> AccessibleTextState?
    func prepare(process:Int32,isCurrent:@escaping @Sendable () async -> Bool) async -> FocusTarget
    func replace(_ change:LocalizedTextReplacement,target:TargetID,
                 authorize:@escaping @Sendable () async -> Bool,
                 emit:@escaping @Sendable () async -> Bool) async -> LocalizedReplacementOutcome
    func replaceReporting(_ change:LocalizedTextReplacement,target:TargetID,
                          authorize:@escaping @Sendable () async -> Bool,
                          recover:@escaping @Sendable (_ needsText:Bool) async -> FocusReadback?,
                          emit:@escaping @Sendable () async -> Bool) async -> LocalizedReplacementReport
}
extension FocusProbe {
    func rexPrompt(for target: TargetID) async -> RexPrompt? { nil }
    func textState(for target:TargetID) async -> AccessibleTextState? {await textState(for:target,requiringSelectableRange:false)}
    func textState(for target:TargetID, requiringSelectableRange:Bool) async -> AccessibleTextState? {nil}
    func prepare(process:Int32,isCurrent:@escaping @Sendable () async -> Bool) async -> FocusTarget {await read(process:process)}
    func replace(_ change:LocalizedTextReplacement,target:TargetID,authorize:@escaping @Sendable () async -> Bool,
                 emit:@escaping @Sendable () async -> Bool) async -> LocalizedReplacementOutcome {.unavailable}
    func replaceReporting(_ change:LocalizedTextReplacement,target:TargetID,authorize:@escaping @Sendable () async -> Bool,
                          recover:@escaping @Sendable (_ needsText:Bool) async -> FocusReadback?,
                          emit:@escaping @Sendable () async -> Bool) async -> LocalizedReplacementReport {
        .init(await replace(change,target:target,authorize:authorize,emit:emit))
    }
}
enum FocusCapability {
    static let museBundleIdentifier="com.meta.endo"
    static func classify(role:String?,subrole:String?,enabled:Bool?,bundleIdentifier:String?=nil,labels:[String]=[]) -> TargetCapability {
        if subrole==kAXSecureTextFieldSubrole {return .protected}
        if enabled==false {return .noneditable}
        guard let role else {return .unavailable}
        if role==kAXButtonRole,enabled==true,bundleIdentifier==museBundleIdentifier {
            for label in labels {
                let name=label.split(whereSeparator:\.isWhitespace).joined(separator:" ")
                let messageField=name.hasPrefix("Message in ") || name.hasPrefix("メッセージ ")
                if messageField,name.contains("ファイルを添付"),name.contains("送信") {
                    return .finalOnly(name)
                }
            }
        }
        guard role==kAXTextFieldRole || role==kAXTextAreaRole || role==kAXComboBoxRole else {return .noneditable}
        return .editable
    }
}
enum ManualAccessibilityState: Sendable {case unsupported,disabled,enabled}
/// AXへのアクセスを差し替え、情報公開前後の取得と拒否条件を検証する。
protocol FocusAccessibilityAccess: Sendable {
    associatedtype Element
    func application(process:Int32)->Element
    func queryApplicationRole(in app:Element)->Int32
    func focusedElement(in app:Element)->Element?
    func capability(of element:Element)->TargetCapability
    func elementsEqual(_ lhs:Element,_ rhs:Element)->Bool
    func manualAccessibility(in app:Element)->ManualAccessibilityState
    func enableManualAccessibility(in app:Element)->Bool
    func canSelectText(in element:Element)->Bool
    func rexPrompt(of element: Element) -> RexPrompt?
    func textState(of element:Element)->AccessibleTextState?
    func select(_ range:NSRange,in element:Element)->Bool
}
extension FocusAccessibilityAccess {
    func rexPrompt(of element: Element) -> RexPrompt? { nil }
    func queryApplicationRole(in app:Element)->Int32 {AXError.notImplemented.rawValue}
    func canSelectText(in element:Element)->Bool {false}
    func textState(of element:Element)->AccessibleTextState? {nil}
    func select(_ range:NSRange,in element:Element)->Bool {false}
}
private struct NativeFocusAccessibilityAccess: FocusAccessibilityAccess {
    private static var manualAttribute:CFString {"AXManualAccessibility" as CFString}
    private func string(_ element: AXUIElement, _ name: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element,name as CFString,&value) == .success else {return nil}
        return value as? String
    }
    func application(process:Int32)->AXUIElement {
        let app=AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(app,0.15)
        return app
    }
    func queryApplicationRole(in app:AXUIElement)->Int32 {
        var role:CFTypeRef?
        return AXUIElementCopyAttributeValue(app,kAXRoleAttribute as CFString,&role).rawValue
    }
    func focusedElement(in app:AXUIElement)->AXUIElement? {
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app,kAXFocusedUIElementAttribute as CFString,&focused) == .success,
              let focused,CFGetTypeID(focused)==AXUIElementGetTypeID() else {return nil}
        let element=unsafeDowncast(focused,to:AXUIElement.self)
        AXUIElementSetMessagingTimeout(element,0.15)
        return element
    }
    func capability(of element:AXUIElement)->TargetCapability {
        var values:CFArray?
        let names=[kAXRoleAttribute,kAXSubroleAttribute,kAXEnabledAttribute] as CFArray
        if AXUIElementCopyMultipleAttributeValues(element,names,[],&values) == .success,
           let values=values as? [Any],values.count==3 {
            return classify(element,role:values[0] as? String,subrole:values[1] as? String,enabled:values[2] as? Bool)
        }
        // 一括取得を実装していない入力先でも、従来の確認を省略しない。
        let role=string(element,kAXRoleAttribute),subrole=string(element,kAXSubroleAttribute)
        var enabled:CFTypeRef?
        let status=AXUIElementCopyAttributeValue(element,kAXEnabledAttribute as CFString,&enabled)
        return classify(element,role:role,subrole:subrole,enabled:status == .success ? enabled as? Bool:nil)
    }
    private func classify(_ element:AXUIElement,role:String?,subrole:String?,enabled:Bool?) -> TargetCapability {
        var pid:pid_t=0
        guard role==kAXButtonRole,subrole != kAXSecureTextFieldSubrole,enabled==true,
              AXUIElementGetPid(element,&pid) == .success,
              NSRunningApplication(processIdentifier:pid)?.bundleIdentifier==FocusCapability.museBundleIdentifier else {
            return FocusCapability.classify(role:role,subrole:subrole,enabled:enabled)
        }
        let labels=[kAXTitleAttribute,kAXDescriptionAttribute,kAXHelpAttribute].compactMap {string(element,$0)}
        return FocusCapability.classify(role:role,subrole:subrole,enabled:enabled,
                                        bundleIdentifier:FocusCapability.museBundleIdentifier,labels:labels)
    }
    func elementsEqual(_ lhs:AXUIElement,_ rhs:AXUIElement)->Bool {CFEqual(lhs,rhs)}
    func manualAccessibility(in app:AXUIElement)->ManualAccessibilityState {
        var settable:DarwinBoolean=false
        guard AXUIElementIsAttributeSettable(app,Self.manualAttribute,&settable) == .success,settable.boolValue else {return .unsupported}
        var value:CFTypeRef?
        guard AXUIElementCopyAttributeValue(app,Self.manualAttribute,&value) == .success,
              let enabled=value as? Bool else {return .unsupported}
        return enabled ? .enabled:.disabled
    }
    func enableManualAccessibility(in app:AXUIElement)->Bool {
        AXUIElementSetAttributeValue(app,Self.manualAttribute,kCFBooleanTrue) == .success
    }
    func canSelectText(in element:AXUIElement)->Bool {
        var settable:DarwinBoolean=false
        return AXUIElementIsAttributeSettable(element,kAXSelectedTextRangeAttribute as CFString,&settable) == .success && settable.boolValue
    }
    func rexPrompt(of element: AXUIElement) -> RexPrompt? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success,
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.superlogical.rex",
              string(element, kAXRoleAttribute) == kAXTextAreaRole,
              string(element, kAXDescriptionAttribute) == "Terminal",
              string(element, kAXSelectedTextAttribute)?.isEmpty != false,
              let screen = string(element, kAXValueAttribute) else { return nil }
        return RexPrompt.parse(screen)
    }
    func textState(of element:AXUIElement)->AccessibleTextState? {
        var count:CFTypeRef?
        guard AXUIElementCopyAttributeValue(element,kAXNumberOfCharactersAttribute as CFString,&count) == .success,
              let count=count as? Int,count>=0,count<=LocalizedTextPlan.maximumUTF16 else {return nil}
        var values:CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element,[kAXValueAttribute,kAXSelectedTextRangeAttribute,kAXSelectedTextAttribute] as CFArray,[],&values) == .success,
              let values=values as? [Any],values.count==3,let text=values[0] as? String,
              text.utf16.count==count,CFGetTypeID(values[1] as CFTypeRef)==AXValueGetTypeID() else {return nil}
        let axRange=unsafeDowncast(values[1] as AnyObject,to:AXValue.self)
        var range=CFRange()
        guard AXValueGetType(axRange) == .cfRange,AXValueGetValue(axRange,.cfRange,&range),
              range.location>=0,range.length>=0,range.location<=count,range.length<=count-range.location,
              let selectedText=(values[2] as? String) ?? (range.length==0 ? "":nil) else {return nil}
        let state = AccessibleTextState(value:text,selection:NSRange(location:range.location,length:range.length),selectedText:selectedText)
        guard text.utf16.contains(10) else { return state }
        // Chrome の段落付き編集欄では AXValue と AXSelectedTextRange が数える改行が異なる。
        // マーカーで得た欄全体の本文が、数値範囲で読んだ本文とも一致するときだけ変換する。
        var markers: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element,kAXTextMarkerRangeForUIElementParameterizedAttribute as CFString,
                                                         element,&markers) == .success, let markers,
              CFGetTypeID(markers) == AXTextMarkerRangeGetTypeID() else { return state }
        var contents: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element,kAXStringForTextMarkerRangeParameterizedAttribute as CFString,
                                                         markers,&contents) == .success, let indexed = contents as? String else { return nil }
        if indexed.utf16.elementsEqual(text.utf16) { return state }
        var all = CFRange(location: 0, length: indexed.utf16.count)
        var check: CFTypeRef?
        guard let aligned = state.aligned(to: indexed), let span = AXValueCreate(.cfRange, &all),
              AXUIElementCopyParameterizedAttributeValue(element,kAXStringForRangeParameterizedAttribute as CFString,
                                                         span,&check) == .success,
              let checked = check as? String, checked.utf16.elementsEqual(indexed.utf16) else { return nil }
        return aligned
    }
    func select(_ range:NSRange,in element:AXUIElement)->Bool {
        var range=CFRange(location:range.location,length:range.length)
        guard let value=AXValueCreate(.cfRange,&range) else {return false}
        return AXUIElementSetAttributeValue(element,kAXSelectedTextRangeAttribute as CFString,value) == .success
    }
}
/// AXの実体と同期問い合わせはこのactorだけが所有する。
actor NativeFocusProbe<Access:FocusAccessibilityAccess>: FocusProbe {
    private let access:Access
    private let waitForAccessibility:@Sendable () async throws -> Void
    private let waitForEdit:@Sendable () async throws -> Void
    private let recoveryNow:@Sendable () -> ContinuousClock.Instant
    private let reportRecovery:@Sendable (FocusRecoveryDiagnostic) async -> Void
    private var previous:Access.Element?
    private var process:Int32=0
    private var identity:UInt64=0
    private var editing=false
    init(access:Access,waitForAccessibility:@escaping @Sendable () async throws -> Void={try await Task.sleep(for:.milliseconds(100))},
         waitForEdit:@escaping @Sendable () async throws -> Void={try await Task.sleep(for:.milliseconds(10))},
         recoveryNow:@escaping @Sendable () -> ContinuousClock.Instant={.now},
         reportRecovery:@escaping @Sendable (FocusRecoveryDiagnostic) async -> Void={_ in}) {
        self.access=access;self.waitForAccessibility=waitForAccessibility;self.waitForEdit=waitForEdit
        self.recoveryNow=recoveryNow;self.reportRecovery=reportRecovery
    }
    func read(process:Int32) async -> FocusTarget {
        guard process>0,!Task.isCancelled else {return .init(id:nil,capability:.unavailable)}
        let app=access.application(process:process)
        let element=access.focusedElement(in:app)
        return target(element:element,capability:element.map {access.capability(of:$0)} ?? .unavailable,process:process)
    }
    func rexPrompt(for target: TargetID) async -> RexPrompt? {
        guard !Task.isCancelled, process == target.process, identity == target.element, let previous,
              let element = access.focusedElement(in: access.application(process: process)),
              access.elementsEqual(previous, element), access.capability(of: element) == .editable else { return nil }
        return access.rexPrompt(of: element)
    }
    func textState(for target:TargetID, requiringSelectableRange:Bool) async -> AccessibleTextState? {
        guard !Task.isCancelled,process==target.process,identity==target.element,let previous else {return nil}
        let app=access.application(process:target.process)
        guard let element=access.focusedElement(in:app),access.elementsEqual(previous,element),
              access.capability(of:element) == .editable,!Task.isCancelled,
              !requiringSelectableRange || access.canSelectText(in:element) else {return nil}
        return access.textState(of:element)
    }
    func prepare(process:Int32,isCurrent:@escaping @Sendable () async -> Bool) async -> FocusTarget {
        let unavailable=FocusTarget(id:nil,capability:.unavailable)
        guard process>0,!Task.isCancelled,await isCurrent(),!Task.isCancelled else {return unavailable}
        let app=access.application(process:process)
        var element=access.focusedElement(in:app)
        var capability=element.map {access.capability(of:$0)} ?? .unavailable
        guard capability == .unavailable else {return target(element:element,capability:capability,process:process)}
        let attempt=UUID(),started=recoveryNow(),deadline=started.advanced(by:.seconds(3))
        var roleStatus:Int32?,manual=FocusRecoveryDiagnostic.Manual.notAttempted,retries=0
        await reportRecovery(.init(attempt:attempt,phase:.before,capability:capability,outcome:.started))
        func interruption() async -> FocusRecoveryDiagnostic.Outcome? {
            if Task.isCancelled {return .cancelled}
            if !(await isCurrent()) {return .invalidated}
            return Task.isCancelled ? .cancelled:nil
        }
        func finish(_ outcome:FocusRecoveryDiagnostic.Outcome) async -> FocusTarget {
            let elapsed=started.duration(to:recoveryNow()).components
            await reportRecovery(.init(attempt:attempt,phase:.after,capability:capability,outcome:outcome,
                                       roleQueryStatus:roleStatus,manual:manual,retries:retries,
                                       milliseconds:Double(elapsed.seconds)*1000+Double(elapsed.attoseconds)/1e15))
            guard outcome == .recovered || outcome == .rejected else {return unavailable}
            return target(element:element,capability:capability,process:process)
        }
        if let reason=await interruption() {return await finish(reason)}
        // 役割の照会でAX情報の公開を始めるアプリにも対応する。設定値は変更しない。
        roleStatus=access.queryApplicationRole(in:app)
        if let reason=await interruption() {return await finish(reason)}
        switch access.manualAccessibility(in:app) {
        case .unsupported:manual = .unsupported
        case .enabled:manual = .alreadyEnabled
        case .disabled:
            if let reason=await interruption() {return await finish(reason)}
            manual=access.enableManualAccessibility(in:app) ? .enabled:.failed
        }
        if let reason=await interruption() {return await finish(reason)}
        if roleStatus != 0,manual == .unsupported || manual == .failed {return await finish(.unavailable)}
        // 開始時だけ、100ms間隔・30回・3秒を上限に再取得する。期限は問い合わせ後も確認する。
        for _ in 0..<30 {
            if recoveryNow()>=deadline {return await finish(.timedOut)}
            do {try await waitForAccessibility()} catch {return await finish(.cancelled)}
            if let reason=await interruption() {return await finish(reason)}
            if recoveryNow()>=deadline {return await finish(.timedOut)}
            element=access.focusedElement(in:app);retries += 1
            capability=element.map {access.capability(of:$0)} ?? .unavailable
            if let reason=await interruption() {return await finish(reason)}
            if recoveryNow()>=deadline {return await finish(.timedOut)}
            if capability != .unavailable {return await finish(capability.permitsInput ? .recovered:.rejected)}
        }
        return await finish(.timedOut)
    }
    private func target(element:Access.Element?,capability:TargetCapability,process:Int32)->FocusTarget {
        guard let element,!Task.isCancelled else {return .init(id:nil,capability:.unavailable)}
        let sameProcess=self.process == process
        var sameElement=false
        if let previous {sameElement=access.elementsEqual(previous,element)}
        if !sameProcess || !sameElement {identity += 1;previous=element;self.process=process}
        let id=TargetID(process:process,element:identity)
        // AXが確認できない欄を互換入力へ自動昇格しない。
        return .init(id:id,capability:capability)
    }
    // editingで一つの置換だけが所有する。AX照合と同じactorからのみ更新する。
    private struct EditProgress {
        var stage=LocalizedEditDiagnostic.Stage.validation
        var reason=LocalizedEditDiagnostic.Reason.none
        var waits=0
        var issued=false
    }
    private var editProgress=EditProgress()
    func replace(_ change:LocalizedTextReplacement,target:TargetID,authorize:@escaping @Sendable () async -> Bool,
                 emit:@escaping @Sendable () async -> Bool) async -> LocalizedReplacementOutcome {
        await replaceReporting(change,target:target,authorize:authorize,emit:emit).outcome
    }
    func replaceReporting(_ change:LocalizedTextReplacement,target:TargetID,authorize:@escaping @Sendable () async -> Bool,
                          recover:@escaping @Sendable (_ needsText:Bool) async -> FocusReadback?={_ in nil},
                          emit:@escaping @Sendable () async -> Bool) async -> LocalizedReplacementReport {
        guard !editing else {return .init(.stopped(issued:false),diagnostic:.init(stage:.validation,reason:.busy))}
        editing=true;defer {editing=false}
        editProgress = .init()
        func report(_ outcome:LocalizedReplacementOutcome, boundaryChange:TextAcknowledgment.BoundaryChange?=nil)->LocalizedReplacementReport {
            .init(outcome,diagnostic:.init(stage:editProgress.stage,reason:editProgress.reason,waits:editProgress.waits,issued:editProgress.issued,fallbackAllowed:outcome == .unavailable),boundaryChange:boundaryChange)
        }
        func stopped()->LocalizedReplacementReport {report(.stopped(issued:editProgress.issued))}
        func currentElement() async -> Access.Element? {
            guard process==target.process,identity==target.element,let previous else {editProgress.reason = .targetChanged;return nil}
            let app=access.application(process:target.process)
            if let element=access.focusedElement(in:app) {
                guard access.elementsEqual(previous,element) else {editProgress.reason = .targetChanged;return nil}
                let capability=access.capability(of:element)
                if capability == .editable {return element}
                guard capability == .unavailable else {editProgress.reason = .targetChanged;return nil}
            }
            guard await recover(false) != nil,await authorized(),process==target.process,identity==target.element else {
                editProgress.reason = .targetChanged;return nil
            }
            return self.previous
        }
        func authorized() async -> Bool {
            guard !Task.isCancelled else {editProgress.reason = .cancelled;return false}
            guard await authorize(),!Task.isCancelled else {editProgress.reason = .cancelled;return false}
            return true
        }
        func read(_ element:Access.Element,recheck:Bool=true) async -> AccessibleTextState? {
            if let value=access.textState(of:element) {return value}
            if recheck,let recovered=await recover(true)?.text,await authorized() {return recovered}
            editProgress.reason = .textUnavailable
            return nil
        }
        func wait() async -> Bool {
            editProgress.waits += 1
            do {try await waitForEdit();return true} catch {editProgress.reason = .cancelled;return false}
        }
        func mismatchReason(_ state: AccessibleTextState) -> LocalizedEditDiagnostic.Reason {
            if !change.expectedTail.isEmpty, state.value.isEmpty, state.selection == NSRange(location: 0, length: 0),
               state.selectedText.isEmpty { return .fieldCleared }
            return .textMismatch
        }
        let maxWaits = change.dictationBounds == nil ? 5 : 20
        func confirmSelection(from previous:AccessibleTextState,to expected:AccessibleTextState) async -> Bool {
            for attempt in 0...maxWaits {
                guard await authorized(),let element=await currentElement(),let actual=await read(element) else {return false}
                if actual.matches(expected) {return true}
                guard actual.value.utf16.elementsEqual(expected.value.utf16) else {editProgress.reason = mismatchReason(actual);return false}
                guard actual.selection==previous.selection || actual.selection==expected.selection,
                      actual.selectedText.utf16.elementsEqual(previous.selectedText.utf16) || actual.selectedText.utf16.elementsEqual(expected.selectedText.utf16) else {editProgress.reason = .selectionMismatch;return false}
                guard attempt<maxWaits else {editProgress.reason = .timeout;return false}
                guard await wait() else {return false}
            }
            return false
        }
        guard await authorized(),let element=await currentElement() else {return stopped()}
        guard access.canSelectText(in:element) else {editProgress.reason = .unsupported;return report(.unavailable)}
        guard var state=await read(element,recheck:false) else {
            return change.expectedCaretUTF16 == nil ? report(.unavailable) : stopped()
        }
        var validationFailure = LocalizedEditDiagnostic.Reason.textMismatch
        func validatedPlan(for state: AccessibleTextState) -> LocalizedTextPlan? {
            do { return try LocalizedTextPlan(change: change, state: state) }
            catch { validationFailure = error; return nil }
        }
        var candidate = validatedPlan(for: state)
        // 直前の文字発行の反映だけを有限回待つ。
        for _ in 0..<5 where candidate==nil {
            guard state.selection.length==0,state.selectedText.isEmpty else {editProgress.reason = .selectionMismatch;return stopped()}
            guard await wait(),await authorized(),let element=await currentElement(),let fresh=await read(element) else {return stopped()}
            state=fresh;candidate=validatedPlan(for:state)
        }
        guard let plan=candidate else {
            editProgress.reason = mismatchReason(state) == .fieldCleared ? .fieldCleared : validationFailure
            return stopped()
        }
        guard await authorized(),let element=await currentElement(),let actual=await read(element) else {return stopped()}
        guard actual.matches(plan.original) else {editProgress.reason = mismatchReason(actual);return stopped()}
        if change.dictationBounds != nil, plan.original.value.utf16.elementsEqual(plan.replaced.value.utf16) {
            editProgress.stage = .finished
            return report(.applied)
        }
        // 選択を一度でも変更した後は、Backspace経路へ戻さない。
        if plan.selected.selection != plan.original.selection {
            editProgress.stage = .selection
            guard !Task.isCancelled else {editProgress.reason = .cancelled;return stopped()}
            guard let range = actual.nativeRange(for: plan.selected.selection),
                  access.select(range,in:element) else {editProgress.reason = .selectionFailed;return stopped()}
            editProgress.stage = .selectionReadback
            guard await confirmSelection(from:plan.original,to:plan.selected) else {return stopped()}
        }
        editProgress.stage = .publication
        guard await emit() else {editProgress.reason = .publicationFailed;return stopped()}
        editProgress.issued=true;editProgress.stage = .replacementReadback
        for attempt in 0...maxWaits {
            guard await authorized(),let element=await currentElement(),let actual=await read(element) else {return stopped()}
            let boundary = plan.boundaryChange(for: change, actual: actual)
            var expectedCaret = plan.replaced.selection
            if boundary == .nextParagraph { expectedCaret.location += 1 }
            if let boundary, actual.selection == expectedCaret, actual.selectedText.isEmpty {
                editProgress.stage = .finished
                return report(.applied, boundaryChange: boundary)
            }
            if actual.matches(plan.replaced) {
                if plan.restored.selection == plan.replaced.selection {
                    editProgress.stage = .finished
                    return report(.applied)
                }
                editProgress.stage = .restoration
                guard await authorized(),let element=await currentElement(),let fresh=await read(element) else {return stopped()}
                guard fresh.matches(plan.replaced) else {editProgress.reason = mismatchReason(fresh);return stopped()}
                guard !Task.isCancelled else {editProgress.reason = .cancelled;return stopped()}
                guard let range = fresh.nativeRange(for: plan.restored.selection),
                      access.select(range,in:element) else {editProgress.reason = .selectionFailed;return stopped()}
                editProgress.stage = .restorationReadback
                guard await confirmSelection(from:plan.replaced,to:plan.restored) else {return stopped()}
                editProgress.stage = .finished;return report(.applied)
            }
            // Webの入力欄では本文と選択位置が別のタイミングで更新されることがある。
            // 発行前後の値の組み合わせだけを待ち、再発行はしない。
            if change.dictationBounds != nil {
                guard boundary != nil || actual.value.utf16.elementsEqual(plan.selected.value.utf16) || actual.value.utf16.elementsEqual(plan.replaced.value.utf16),
                      actual.selection == plan.selected.selection || actual.selection == expectedCaret,
                      actual.selectedText.isEmpty || actual.selectedText.utf16.elementsEqual(plan.selected.selectedText.utf16)
                else {editProgress.reason = mismatchReason(actual);return stopped()}
            } else if !actual.matches(plan.selected) {
                editProgress.reason = mismatchReason(actual);return stopped()
            }
            guard attempt<maxWaits else {editProgress.reason = .timeout;return stopped()}
            guard await wait() else {return stopped()}
        }
        editProgress.reason = .timeout;return stopped()
    }
}
@MainActor public final class AXFocusService: FocusService,LocalizedTextReplacing {
    private static let recoveryLimit:Duration = .milliseconds(500)
    private static let recoveryInterval:Duration = .milliseconds(40)
    public var onChange: ((FocusSnapshot)->Void)?
    private var generation=FocusGeneration()
    private let probe: any FocusProbe
    private let process: ()->Int32
    private let clock: any SessionClock
    private var polling:Task<Void,Never>?
    private var reading:Task<FocusSnapshot,Never>?
    private var observers:[NSObjectProtocol]=[]
    var ordinaryEditProgress:(()->OrdinaryEditProgress?)?
    public init(clock:any SessionClock=MonotonicSessionClock(),diagnostics:DiagnosticRecorder?=nil) {
        probe=NativeFocusProbe(access:NativeFocusAccessibilityAccess(),reportRecovery:{await diagnostics?.submit($0)})
        process={NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0};self.clock=clock
    }
    init(probe:any FocusProbe,process:@escaping ()->Int32,clock:any SessionClock) {self.probe=probe;self.process=process;self.clock=clock}
    public func prepare() async -> FocusSnapshot {
        observeChanges()
        return await read(preparing:true)
    }
    public func read() async -> FocusSnapshot {await read(preparing:false)}
    public func rexPrompt(in context: InjectionContext) async -> RexPrompt? {
        guard isCurrent(context), let prompt = await probe.rexPrompt(for: context.target), isCurrent(context) else { return nil }
        return prompt
    }
    public func dictationBounds(in context: InjectionContext) async -> DictationTextBounds? {
        guard isCurrent(context),
              let state = await probe.textState(for: context.target, requiringSelectableRange: true),
              isCurrent(context), let selection = Range(state.selection, in: state.value),
              state.value[selection].utf16.elementsEqual(state.selectedText.utf16) else { return nil }
        return .init(before: String(state.value[..<selection.lowerBound]), after: String(state.value[selection.upperBound...]),
                     selected: state.selectedText)
    }
    func captureTextState(context:InjectionContext) async -> AccessibleTextState? {
        guard isCurrent(context) else {return nil}
        return await probe.textState(for:context.target)
    }
    func isCurrent(_ context:InjectionContext) -> Bool {
        generation.epoch==context.epoch && generation.target?.id==context.target && process()==context.target.process
    }
    private func read(preparing:Bool) async -> FocusSnapshot {
        if let reading {
            let snapshot=await reading.value
            guard snapshot.epoch==generation.epoch else {return .init(target:.init(id:nil,capability:.unavailable),epoch:generation.epoch)}
            return snapshot
        }
        let request=generation.begin(),pid=process(),before=generation.epoch
        let previous=generation.target
        let task=Task { [self] in
            var target:FocusTarget
            if preparing {
                target=await probe.prepare(process:pid,isCurrent:{ [weak self] in
                    await MainActor.run {
                        guard let self else {return false}
                        return self.generation.request==request && self.process()==pid
                    }
                })
            } else {
                target=await probe.read(process:pid)
                if polling != nil,previous?.permitsInput==true,let expected=previous?.id,expected.process==pid,
                   needsRecovery(target,expected:expected),requestIsCurrent(request,pid:pid) {
                    target=await recoverTarget(expected:expected,request:request)
                }
            }
            if !Task.isCancelled,generation.request==request,pid != process() {
                invalidate()
            }
            guard !Task.isCancelled,generation.accept(target,request:request) else {
                let changed=generation.request != request || pid != process()
                return FocusSnapshot(target:.init(id:nil,capability:.unavailable),epoch:generation.epoch,
                                     invalidation:changed ? .changed:nil)
            }
            let knownChange=target.capability == .unavailable && target.id != nil && previous?.permitsInput==true && target.id != previous?.id
            let snapshot=FocusSnapshot(target:target,epoch:generation.epoch,invalidation:knownChange ? .changed:nil)
            if before != snapshot.epoch {onChange?(snapshot)}
            return snapshot
        }
        reading=task
        let snapshot=await withTaskCancellationHandler(operation:{await task.value},onCancel:{task.cancel()})
        reading=nil
        guard snapshot.epoch==generation.epoch else {return .init(target:.init(id:nil,capability:.unavailable),epoch:generation.epoch)}
        return snapshot
    }
    private func requestIsCurrent(_ request:UInt64,pid:Int32) -> Bool {
        !Task.isCancelled && generation.request==request && process()==pid
    }
    private func needsRecovery(_ target:FocusTarget,expected:TargetID) -> Bool {
        target.inputIssue == .unavailable && (target.id==nil || target.id==expected)
    }
    private func recoverTarget(expected:TargetID,request:UInt64) async -> FocusTarget {
        let unavailable=FocusTarget(id:nil,capability:.unavailable)
        return await retryWhileCurrent({self.requestIsCurrent(request,pid:expected.process)}) { [self] in
            let candidate=await probe.read(process:expected.process)
            guard !needsRecovery(candidate,expected:expected) else {return nil}
            guard candidate.id==expected,candidate.permitsInput,let progress=ordinaryEditProgress?() else {return candidate}
            guard let expectedState=progress.expectedState else {return unavailable}
            // 発行済みキーの反映が遅れても、同じ期限内で本文とキャレットの一致を待つ。
            guard let actual=await probe.textState(for:expected),actual.matches(expectedState),
                  requestIsCurrent(request,pid:expected.process) else {return nil}
            let confirmed=await probe.read(process:expected.process)
            return needsRecovery(confirmed,expected:expected) ? nil:confirmed
        } ?? unavailable
    }
    private func retryWhileCurrent<Result:Sendable>(_ isCurrent:@escaping @MainActor ()->Bool,
                                                     attempt:@escaping @MainActor () async -> Result?) async -> Result? {
        let deadline=clock.elapsed+Self.recoveryLimit
        let (results,continuation)=AsyncStream<Result>.makeStream(bufferingPolicy:.bufferingNewest(1))
        // 同期AXが応答しない場合も、期限が来れば問い合わせ結果を待たずに終了する。
        let expiry=Task {
            try? await clock.sleep(for:max(.zero,deadline-clock.elapsed))
            continuation.finish()
        }
        let attempts=Task { [self] in
            defer {continuation.finish()}
            while !Task.isCancelled,isCurrent(),clock.elapsed<deadline {
                if let result=await attempt() {
                    continuation.yield(result);return
                }
                guard !Task.isCancelled,isCurrent(),clock.elapsed<deadline else {return}
                do {try await clock.sleep(for:min(Self.recoveryInterval,max(.zero,deadline-clock.elapsed)))}
                catch {return}
            }
        }
        defer {expiry.cancel();attempts.cancel()}
        var iterator=results.makeAsyncIterator()
        let result=await iterator.next()
        return !Task.isCancelled && isCurrent() && clock.elapsed<deadline ? result:nil
    }
    public func invalidate() {
        invalidate(.changed)
    }
    private func invalidate(_ issue:TargetIssue) {
        reading?.cancel();generation.invalidate()
        onChange?(.init(target:.init(id:nil,capability:.unavailable),epoch:generation.epoch,invalidation:issue))
    }
    func replace(_ change:LocalizedTextReplacement,context:InjectionContext,permit:@escaping @MainActor ()->Bool,
                 emit:@escaping @MainActor () -> Bool) async -> LocalizedReplacementOutcome {
        await replaceReporting(change,context:context,permit:permit,emit:emit).outcome
    }
    func replaceReporting(_ change:LocalizedTextReplacement,context:InjectionContext,permit:@escaping @MainActor ()->Bool,
                          emit:@escaping @MainActor () -> Bool) async -> LocalizedReplacementReport {
        let snapshot=await read()
        guard permit(),!Task.isCancelled else {return .init(.stopped(issued:false))}
        guard snapshot.epoch==context.epoch,snapshot.target.id==context.target,snapshot.target.permitsInput else {
            return .init(.stopped(issued:false),diagnostic:.init(stage:.validation,reason:.targetChanged))
        }
        let authorized:@MainActor @Sendable ()->Bool = { [weak self] in
            guard let self else {return false}
            return permit() && !Task.isCancelled && self.isCurrent(context)
        }
        let report=await probe.replaceReporting(change,target:context.target,authorize:{await authorized()},recover:{ [weak self] needsText in
            await self?.recheckLocalizedFocus(context,needsText:needsText,authorized:authorized)
        },emit:{
            // actorから戻った後も許可・前面PIDと発行を同じMainActor処理単位で確認する。
            await MainActor.run {authorized() && emit()}
        })
        if report.diagnostic.reason == .targetChanged,authorized() {invalidate()}
        return report
    }
    private func recheckLocalizedFocus(_ context:InjectionContext,needsText:Bool,authorized:@escaping @MainActor ()->Bool) async -> FocusReadback? {
        let result:FocusReadback?=await retryWhileCurrent(authorized) { [self] in
            let candidate=await probe.read(process:context.target.process)
            guard authorized(),!needsRecovery(candidate,expected:context.target) else {return nil}
            guard candidate.id==context.target,candidate.permitsInput else {
                let issue=candidate.inputIssue ?? .changed
                invalidate(issue == .unavailable ? .changed:issue)
                return nil
            }
            guard needsText else {return .init(text:nil)}
            guard let state=await probe.textState(for:context.target) else {return nil}
            return .init(text:state)
        }
        if result==nil,authorized() {invalidate(.unavailable)}
        return result
    }
    public func start() {
        guard polling==nil else {return}
        observeChanges()
        polling=Task { [self] in
            while !Task.isCancelled {
                _=await read()
                do {try await clock.sleep(for:.milliseconds(100))} catch {break}
            }
        }
    }
    private func observeChanges() {
        guard observers.isEmpty else {return}
        let center=NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification,NSWorkspace.activeSpaceDidChangeNotification] {
            observers.append(center.addObserver(forName:name,object:nil,queue:.main) { [weak self] _ in
                MainActor.assumeIsolated {self?.invalidate()}
            })
        }
    }
    public func stop() async {
        for observer in observers {NSWorkspace.shared.notificationCenter.removeObserver(observer)}
        observers=[];let task=polling;task?.cancel();reading?.cancel();await task?.value
        if let reading {_=await reading.value}
        polling=nil;reading=nil;invalidate()
    }
}
