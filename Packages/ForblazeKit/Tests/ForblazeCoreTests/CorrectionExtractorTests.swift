import Testing
import ForblazeCore

struct CorrectionExtractorTests {
    @Test func keepsJustOneNameIncludingUnchangedLatinLetters() {
        for (before, after) in [("残り火","Nokoribi"),("コーデックス","Codex"),("スイフトUI","SwiftUI"),
                                ("ファイヤーベース","Firebase"),("フォルブレイズ","forblaze"),("Gitハブ","GitHub")] {
            let result = CorrectionExtractor.extract(from:"🍎では、\(before)を使おう。", to:"🍎では、\(after)を使おう。")
            #expect(result == DictionaryRule(source:before,replacement:after))
        }
    }

    @Test func ignoresRewritingMultipleEditsIMEDigitsAndSensitiveTokens() {
        for (before,after) in [
            ("コーデックス","コーデックス"),("残り火",""),("","Codex"),("いいと思う","良いと思います"),
            ("明日","明後日"),("使用","仕様"),("100円","200円"),("こんにちは。","こんにちは！"),
            ("残り火を使う","Nokoribiで試す"),("アプリとテスト","AppとTest"),("コーデックス","こーでっくす"),
            ("コーデックス","Co"),("コーデックス","Codex123"),("コーデックス","Codex\n"),
            ("コーデックス","Codex => Test"),("コーデックス","Codex" + String(repeating:"x",count:40)),
            ("https://テスト.example","https://Test.example"),("テスト@sample.com","Test@sample.com"),
            ("パスワードはテスト","パスワードはSecret"),("APIキーはテスト","APIキーはSecret"),
            ("foo_テスト","foo_Test"),("サブテスト用","サブTest用"),("コーデックス。","Codex！")
        ] {
            #expect(CorrectionExtractor.extract(from:before,to:after) == nil)
        }
    }
}
