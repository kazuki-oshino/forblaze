import ApplicationServices
import Foundation
import Testing
@testable import ForblazeMacOS

struct TextSelectionTests {
    @Test func onlyTheSelectionIsReadEvenForReadOnlyText() throws {
        let result = try TextSelection.extract { attribute, _ in
            switch attribute {
            case kAXSubroleAttribute: return nil
            case kAXSelectedTextAttribute: return "　タイトル\n本文 \n" as CFString
            default: Issue.record("選択範囲に不要な属性の要求"); return nil
            }
        }
        #expect(result == "タイトル\n本文")
    }

    @Test func secureTextNeverLeavesTheControl() {
        #expect(throws: TextSelection.Failure.protected) {
            try TextSelection.extract { attribute, _ in
                if attribute == kAXSubroleAttribute { return kAXSecureTextFieldSubrole as CFString }
                Issue.record("保護された入力欄に選択文字列を要求した")
                return "secret" as CFString
            }
        }
    }

    @Test func webSelectionCanUseTheSelectedMarkerRange() throws {
        let marker = NSObject()
        let value = try TextSelection.extract { attribute, parameter in
            switch attribute {
            case kAXSelectedTextMarkerRangeAttribute: return marker
            case kAXStringForTextMarkerRangeParameterizedAttribute:
                #expect(parameter === marker)
                return "Webページの一部" as CFString
            case kAXValueAttribute: Issue.record("本文を要求した"); return nil
            default: return nil
            }
        }
        #expect(value == "Webページの一部")
    }

    @Test func rangeOnlyControlReadsOnlySelectedRange() throws {
        var span = CFRange(location: 10, length: 3)
        let selection = try #require(AXValueCreate(.cfRange, &span))
        let value = try TextSelection.extract { attribute, parameter in
            switch attribute {
            case kAXSelectedTextRangeAttribute: return selection
            case kAXStringForRangeParameterizedAttribute:
                #expect(parameter === selection)
                return "部分的" as CFString
            case kAXValueAttribute: Issue.record("本文を要求した"); return nil
            default: return nil
            }
        }
        #expect(value == "部分的")
    }

    @Test func missingOrBlankSelectionsCannotFallBackToTheWholeDocument() {
        for text: String? in [nil, "", " \n　"] {
            #expect(throws: TextSelection.Failure.empty) {
                try TextSelection.extract { attribute, _ in
                    switch attribute {
                    case kAXSelectedTextAttribute: return text as CFString?
                    case kAXValueAttribute: Issue.record("本文を要求した"); return "全文" as CFString
                    default: return nil
                    }
                }
            }
        }
    }
}
