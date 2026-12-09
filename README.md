# MeetRecorder

Safari で開いている Google Meet の音声（ScreenCaptureKit）とマイクの自分の声（AVAudioEngine）を同時に取得し、`.m4a`（AAC）ファイルへミックス録音する macOS アプリです。

## 動作環境
* macOS 13.0 以降（macOS 13.7.8 で動作確認済み）
* Swift 5.8 以降（Xcode Command Line Tools のみでビルド可能）

## ビルド方法
```bash
make app
```
`dist/MeetRecorder.app` が生成され、アドホック署名されます。

テストは `make test` で実行します。

### 署名（初回だけ）
```bash
make signing-cert
```
署名用の自己署名証明書「MeetRecorder Local Signing」をログインキーチェーンに作ります。これがあると `make app` はその証明書で署名するので、ビルドし直しても「画面収録」と「マイク」の許可が外れません。無いときはアドホック署名になり、ビルドのたびに許可を取り直すことになります。

アイコン（`Resources/AppIcon.icns`）は `scripts/make_icon.swift` で描いています。描画を変えたら `make icon` で作り直してください。

## 使い方
1. `open dist/MeetRecorder.app` で起動します。
2. Safari で Google Meet を開いた状態で「音声テスト開始」を押し、初回のみ「マイク」と「画面収録」の権限を許可します（「画面収録」許可後は一度 `Cmd + Q` で再起動してください）。
3. 「Safari（Google Meet）音声」と「マイク（自分の声）」のメーター反応を確認し、「録音開始」で録音します。
4. デフォルトの保存先は `~/Music/MeetRecorder` です（「個別ファイルも同時に保存する」をオンにすると `_safari.m4a` と `_mic.m4a` も同時出力されます）。

## 保存の仕組み
録音中は 16bit PCM の `.caf` に書き込み、録音を停止すると `.m4a` に変換して `.caf` を削除します。録音中にアプリが落ちても、`.caf` は途中まで再生できます（QuickTime Player 等で開けます）。変換に失敗したときは `.caf` のまま残ります。

録音中にアプリを終了しようとすると確認が出て、録音を停止して変換が終わってから終了します。
