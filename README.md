# forblaze

macOS向けの日本語音声入力アプリ。
ローカルで動作し完全無料。
キーを押して話すと、入力中のアプリに文字が入る。音声認識モデルはAppleとCohereから選べる。
個人辞書や、声に合わせて画面の縁が燃える「フォルブレイズモード」もある。

## 動作環境

macOS 26以降のApple Silicon Macが必要。
ビルドにはXcode 27以降、Python 3、[just](https://github.com/casey/just)を使う。Xcode 27.2でビルドを確認している。
インストールには自分のApple Development署名証明書を用意する。

## インストール

ソースからビルドする。

```sh
git clone https://github.com/kazuki-oshino/forblaze.git
cd forblaze
just build
```

署名証明書の名前またはSHA-1を指定して署名し、`/Applications/forblaze.app`へインストールする。

```sh
FORBLAZE_SIGNING_IDENTITY='自分のApple Development署名の名前またはSHA-1' just signing-check
just install
just run
```

更新するときはアプリを終了し、`git pull --ff-only`の後にビルドから同じ手順を繰り返す。

## 使い方

1. メニューバーのforblazeから設定を開き、「アクセス権」で使用するモデルに必要な権限を許可する。
2. 入力したい欄をクリックし、F8を押して話す。もう一度F8を押すと終了する。
3. キーは設定の「一般」で変更できる。よく使う単語の表記は「個人辞書」に登録する。

手入力や入力先の切り替えでも音声入力は終了する。パスワード欄など、入力できない欄もある。

### 認識モデルを選ぶ

「設定」→「音声入力」→「使用するモデル」で切り替えられる。

| モデル | 録音中 | 停止後 | アプリ内の初回ダウンロード |
| --- | --- | --- | --- |
| Apple | Appleで入力欄に仮表示 | Appleで確定 | macOSが日本語モデルを必要に応じて取得 |
| [Cohere Transcribe 2 Nano](https://huggingface.co/FluidInference/cohere-transcribe-2.0-nano-coreml) | Nanoで入力欄に仮表示 | Nanoで確定 | 約530 MB |
| [Cohere Transcribe 2（通常版）](https://huggingface.co/FluidInference/cohere-transcribe-2.0-coreml) | Appleで入力欄に仮表示 | 通常版で確定 | 約4.26 GB |
| [Cohere Transcribe 2（speech.cpp）](https://github.com/nyosegawa/speech.cpp) | Appleで入力欄に仮表示 | 通常版のQ8_0量子化モデルで確定 | 約2.29 GB |
| [Cohere Transcribe 2 Nano（speech.cpp）](https://huggingface.co/sakasegawa/cohere-transcribe-2.0-nano-GGUF) | Appleで入力欄に仮表示 | NanoのQ8_0量子化モデルで確定 | 約493 MB |

Cohereを初めて使うときは、使いたいモデルを選び「ダウンロード」を押す。「準備完了」になれば、音声認識はこのMacで完結する。
Cohereは入力欄の本文とカーソル位置を確認しながら途中結果を表示する。録音キーで停止すると、仮表示と確定文で異なる部分から末尾までを一度に差し替える。

長い録音では、発話の合間にまとまった無音があればそこまでを録音中に認識しておく。先読みの末尾に句点や疑問符が付き、発話が続いたときは、区切りの前後を同じモデルでもう一度認識する。前後の文字が一致し、文が続くと判断できた場合だけ、つなぎ目の記号を読点に変えるか取り除く。本文には元の認識結果を使う。

発話を再開してすぐに停止した場合や、つなぎ目を確認できない場合は、元の記号を残す。先読み自体に失敗した場合は、停止後に録音全体を認識する。

- 文字を選択している場合や、置換範囲を確認できない欄では、途中結果をパネルに表示する。停止時に確定文だけを入力する。
- 手入力や入力先の切り替えで停止した場合は、それ以上書き換えず、確定後に「認識結果をコピー」を使える。反映を確認できない場合も、自動で貼り直さずコピーできるようにする。

Apple・通常版・speech.cpp版では、macOSの音声認識の許可が必要。日本語モデルが未導入の場合は録音開始時にmacOSが取得する。
Cohereを選んだときは録音が10分の上限に達すると中断する。個人辞書の置換はどのモデルでも使える。
speech.cppの通常版とNano版では、音声入力の設定で「言いよどみや繰り返しを省く」をオンにすると、確定文の認識にCohereのクリーンモードを使う。初期設定はオフ。

## 句読点補正

Apple で利用できる Jev による句読点補正は任意で、初期状態はオフ。
使う場合はリポジトリ直下の`.env`に自分のAPIキーを設定し、アプリを再起動して「音声入力」→「句読点を補正する」をオンにする。

```dotenv
TYPESAFE_API_KEY=自分のAPIキー
```

オンの間は句読点の前後の文章をTypeSafeのJev APIへ送信する。音声は送信しない。
送信した文章とAPIの使用量は、このMacの`~/Library/Logs/forblaze/jev/`に保存される。

## 開発

`just check`でテストと構成を確認し、`just build`でビルドする。
初回ビルド時に、GitHubから[speech.cpp v0.17.0](https://github.com/nyosegawa/speech.cpp/releases/tag/v0.17.0)を取得してアプリに同梱する。
ほかのコマンドは`just --list`で確認できる。

## ライセンス

[MIT](LICENSE)
