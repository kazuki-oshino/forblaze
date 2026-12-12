import AppKit
import ApplicationServices

/// 読み取り専用の文書も対象にし、本文やクリップボードにはアクセスしない。
public enum TextSelection {
    enum Failure: LocalizedError {
        case permission, unavailable, protected, empty

        var errorDescription: String? {
            switch self {
            case .permission: "選択した文章の読み上げにはアクセシビリティの許可が必要です。"
            case .unavailable: "このアプリから選択した文章を取得できませんでした。"
            case .protected: "パスワード欄の文字は読み上げられません。"
            case .empty: "読み上げたい文章を選択してください。"
            }
        }
    }

    @MainActor public static func read() async throws -> String {
        guard let process = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            throw Failure.unavailable
        }
        let text = try await read(process: process)
        try Task.checkCancellation()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == process else {
            throw Failure.unavailable
        }
        return text
    }

    @concurrent private static func read(process: pid_t) async throws -> String {
        try Task.checkCancellation()
        guard AXIsProcessTrusted() else { throw Failure.permission }
        let app = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(app, 0.15)
        func focusedElement() throws -> AXUIElement {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { throw Failure.unavailable }
            return unsafeDowncast(value, to: AXUIElement.self)
        }

        let element = try focusedElement()
        AXUIElementSetMessagingTimeout(element, 0.15)
        let text = try extract { name, parameter in
            try Task.checkCancellation()
            var result: CFTypeRef?
            let status: AXError
            if let parameter {
                status = AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &result)
            } else {
                status = AXUIElementCopyAttributeValue(element, name as CFString, &result)
            }
            switch status {
            case .success: return result
            case .attributeUnsupported, .parameterizedAttributeUnsupported, .noValue: return nil
            default: throw Failure.unavailable
            }
        }
        guard try CFEqual(element, focusedElement()) else { throw Failure.unavailable }
        return text
    }

    static func extract(_ read: (String, CFTypeRef?) throws -> CFTypeRef?) throws -> String {
        if try read(kAXSubroleAttribute, nil) as? String == kAXSecureTextFieldSubrole {
            throw Failure.protected
        }
        var selected = try read(kAXSelectedTextAttribute, nil) as? String
        if selected == nil, let range = try read(kAXSelectedTextRangeAttribute, nil),
           CFGetTypeID(range) == AXValueGetTypeID() {
            var span = CFRange()
            guard AXValueGetValue(unsafeDowncast(range, to: AXValue.self), .cfRange, &span),
                  span.location >= 0, span.length > 0 else { throw Failure.empty }
            selected = try read(kAXStringForRangeParameterizedAttribute, range) as? String
        }
        if selected == nil, let marker = try read(kAXSelectedTextMarkerRangeAttribute, nil) {
            selected = try read(kAXStringForTextMarkerRangeParameterizedAttribute, marker) as? String
        }
        guard let text = selected?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { throw Failure.empty }
        return text
    }
}
