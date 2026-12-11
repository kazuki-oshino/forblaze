import AppKit
import SwiftUI
import ForblazeCore

/// 実サービスを起動せず、本番のViewを固定した状態で描画する。
@main struct PanelPreview {
    @MainActor static func main() throws {
        let directory=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let targetCases:[String:(TargetIssue,Bool)]=[
            "target-unavailable":(.unavailable,false),"target-noneditable":(.noneditable,false),
            "target-protected":(.protected,false),"start-canceled":(.changed,false),
            "target-lost":(.unavailable,true),"target-became-noneditable":(.noneditable,true),
            "target-became-protected":(.protected,true)
        ]
        for name in ["recording","silence","preparing","error","suspended","target-stopping","cohere-preparing","cohere-empty","cohere-recording","cohere-finishing","cohere-reading-dark","cohere-reading-light","cohere-long","cohere-overflow"]+targetCases.keys.sorted() {
            let model=DictationViewModel(toggle:{});var state=SessionState();let id=SessionID()
            _=state.handle(.toggle(id))
            if name != "preparing",name != "cohere-preparing",targetCases[name]?.1 != false {_=state.handle(.prepared(id,.init(1)))}
            if name=="error" {_=state.handle(.targetChanged(.init(2)));_=state.handle(.cleaned(id))}
            if name=="target-stopping" {_=state.handle(.targetChanged(.init(2),issue:.unavailable))}
            if let (issue,_)=targetCases[name] {_=state.handle(.failed(id,.target(issue)));_=state.handle(.cleaned(id))}
            if name=="suspended" {_=state.handle(.injectionFailed(id))}
            let testsReadability=name.hasPrefix("cohere-reading-")
            if name=="cohere-finishing" || testsReadability {_=state.handle(.toggle(SessionID()))}
            let sample=testsReadability ? "ここまでが会議の経緯です。参加する方には予定を先に共有して、必要な資料も一緒にお送りします。最新の締め切りは金曜日の午後三時です。":"音声で話した内容がここに表示されます。確定すると入力欄に入ります。"
            let longSample="朝の打ち合わせでは、まず今週の作業を確認しました。日程が決まったものは、あとで一覧にまとめて共有します。配布資料については、図と説明文を見直してから印刷します。午後の会議で進捗をもう一度確認し、追加で必要になった事項を担当者に伝えます。最後に、来週の準備に必要な時間を見積もります。今回の提出期限は金曜日の午後三時です。"
            let transcript:String?
            switch name {
            case "cohere-preparing","cohere-empty":transcript=""
            case "cohere-long":transcript=longSample
            case "cohere-overflow":transcript="前回の打ち合わせでも、参加者全員で今月の方針を確認しました。"+longSample+"変更があれば、次の打ち合わせまでに知らせてください。"
            default:transcript=name.hasPrefix("cohere-") ? sample:nil
            }
            model.update(state:state,preview:transcript)
            model.level=name=="recording" ? 0.04:0
            if name=="preparing" {model.modelProgress=0.45}
            let renderer=ImageRenderer(content:StatusPanelView(model:model,animationEnabled:false).padding(16).background {
                if testsReadability {
                    let light=name.hasSuffix("-light")
                    Canvas { context,size in
                        context.fill(Path(CGRect(origin:.zero,size:size)),with:.color(Color(white:light ? 0.95:0.14)))
                        for y in stride(from:8.0,to:size.height,by:14) {
                            context.fill(Path(CGRect(x:0,y:y,width:size.width,height:2)),with:.color(Color(white:light ? 0.24:0.65)))
                        }
                    }
                } else {Color(white:0.12)}
            })
            renderer.scale=2
            guard let image=renderer.nsImage,let tiff=image.tiffRepresentation,
                  let bitmap=NSBitmapImageRep(data:tiff),let png=bitmap.representation(using:.png,properties:[:]) else {throw CocoaError(.fileWriteUnknown)}
            try png.write(to:directory.appendingPathComponent(name+".png"))
        }
    }
}
