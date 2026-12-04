# 通信調査記録

調査日: 2026-12-04 JST。

## 現在の到達点

公式SDKなしのSwiftクライアントで、提供されたテスト会議への参加と退出に成功しました。JWTはJWTKitでHS256署名し、指定された1Password項目の認証情報をプロセス内で使用しました。Secret、JWT、会議URL、参加パラメーターの実値はGitへ追加していません。

最終の実行では約20秒間接続し、次の通信をProxymanで確認しました。

| 手順 | 実サーバーの観測 |
| --- | --- |
| 会議情報の認証 | `/api/v1/wc/info`がHTTP 200、status=true、rsRes.status=true |
| RWC ping | HTTP 200でRWG接続先と認証情報を取得 |
| WebSocket | HTTP 101で確立。サーバーがevt=0、status=READYを通知 |
| 参加 | クライアントがevt=4301、seq=2を送信。サーバーがevt=4098、res=0を応答 |
| 生存確認 | 約15秒後にクライアントがevt=0、seq=3を送信。サーバーのevt=0応答を確認 |
| 退出 | クライアントがevt=4103、seq=4を送信。サーバーがevt=7939、reason=1を通知 |

秘密値を除いた[通信トレース](live-signaling-trace.json)にflow IDを残しています。メディア用の接続は作成していません。クライアントは音声・映像を送受信しません。

`MeetingSession`はREADY待機、参加応答、正常退出通知、15秒周期のheartbeat、キャンセル、期限を管理します。送信だけで参加・退出成功とは判定しません。退出成功は4104応答、終了通知7939のreason=1または2、退出要求後のWebSocket正常終了1000を対象にしています。実会議で確認したのは7939・reason=1です。他の2経路はローカルfixtureで検証しました。

## 固定した資料

| 資料 | 参照版 |
| --- | --- |
| [meetingsdk-ios](https://github.com/zoom/meetingsdk-ios/tree/2001b19ea0567ad0551b76024ea176f12deee956) | `2001b19ea0567ad0551b76024ea176f12deee956` |
| [meetingsdk-ios-swift](https://github.com/zoom/meetingsdk-ios-swift/tree/904c207cb92bfd4089f27f957b503debf33174ea) | `904c207cb92bfd4089f27f957b503debf33174ea` |
| [firebase-swift](https://github.com/zunda-pixel/firebase-swift/tree/b6b0bf9260ebddb12bb96c97f3b1d10deaaf93e5) | `b6b0bf9260ebddb12bb96c97f3b1d10deaaf93e5` |
| [Web Meeting SDK npm配布物](https://registry.npmjs.org/@zoom/meetingsdk/-/meetingsdk-6.10.5.tgz) | `@zoom/meetingsdk` 6.10.5 |
| [公式API資料](https://developers.zoom.us/docs/api/) | 会議の作成・管理を含むAPIの索引 |
| [iOS SDK導入資料](https://developers.zoom.us/docs/meeting-sdk/ios/integrate/) | MobileRTCフレームワークの導入手順 |
| [Meeting SDK認証仕様](https://developers.zoom.us/docs/meeting-sdk/auth/) | HS256、appKey・mn・role・iat・exp・tokenExp |
| [JWTKit](https://github.com/vapor/jwt-kit/tree/5.9.1) | 5.9.1。実際のrevisionはPackage.resolvedに固定 |

npm tarballのSHA-256は`49505a0e407486a60325b4e1a45e1551a7b706022d75d0fbf7da97d80930679f`です。解析したJSのハッシュと検索位置は[検査結果](web-sdk-observations.json)に記録しています。SDK本体はこのリポジトリに追加していません。

調査の区分は[apple-private-sdk-research](https://github.com/zunda-pixel/apple-private-sdk-research)を参考にしています。宣言の確認、ローカル送受信、Zoomでの実動作を分けます。

## ソースで確認した内容

iOSサンプルの参加処理は`MobileRTCMeetingJoinParam`を作成し、`MobileRTC`の`joinMeeting`を呼び出します。このSwiftコードだけでは、会議参加のネットワークプロトコルは分かりません。

Web SDKのJSを静的に読んだ結果は次の通りです。

| 対象 | 確認した内容 | Swift側 |
| --- | --- | --- |
| 会議情報取得 | `https://zoom.us/api/v1/wc/info`へフォームPOST | `fetchMeetingInfo(fields:)` |
| レスポンス | `status`、`result`、`errorCode`、`errorMessage`を参照 | `MeetingInfoResponse` |
| RWG送信 | JSONテキスト。送信前にseqを増加。初期値1で初回2 | `RWGConnection.send` |
| heartbeat | evt=0。bodyなし | `.heartbeat` |
| join | evt=4097。body内にmeetingtoken | `.join(meetingToken:)` |
| leave | 通常の退出はevt=4103。空のbody | `.leave` |
| launch | READY通知後にevt=4301で参加パラメーターを送信 | `.launch(parameters:)` |
| 参加成功 | evt=4098、body.res=0 | `MeetingSession` |
| 正常退出通知 | evt=7939、reason=1はNormal、reason=2はUserrequest | `MeetingSession` |

これはWeb SDKの確認結果です。native iOSのワイヤー形式と同じであるとは確認していません。公式SDKのJSやWASMを実行・リンクする依存は追加していません。

公式Web SDKにはheartbeat周期や受信の生存確認もあります。`MeetingSession`は15秒周期で送信し、受信が45秒途絶えた場合に接続を失敗扱いにします。`RWGConnection`だけを使用する場合、周期送信は呼び出し元で管理します。

会議情報の`result`は未知のキーを保持します。integerはInt64、その他の数値はDoubleで扱います。Int64を超える整数の完全な精度は保証しません。RWGのバイナリメッセージはDataとして保持し、メディアとして解釈しません。

## 初回のSimulator調査

| 項目 | 観測 |
| --- | --- |
| Simulator | iPhone 18 Pro 3、iOS 27.3 |
| UDID | `9827DCF0-38D0-4F86-9D10-397F6A3B0D50` |
| アプリ | `local.zoompoc.sample`、`MobileRTCSwiftSample` |
| インストール済みframework | MobileRTC 7.2.5、build 40220。Web SDKの調査版とは別 |
| 操作 | 起動後にCustomUIを選択 |
| 結果 | `SDK authentication failed, error code: 11` |
| 公式enumでの意味 | `MobileRTCAuthError_TokenWrong` |
| Proxyman | port 9090、記録有効、system proxy有効、Network Extension無効 |
| HTTPS設定 | `zoom.us`、`*.zoom.us`を復号対象に追加。起動中の3台のSimulatorに証明書を導入 |
| アプリPIDで絞った結果 | `us.telemetry.zoom.us:443`へのCONNECT。Proxyman内部エラー999 |
| キャプチャ識別子 | launch ID `D761D5DD-7896-4BA1-9CE6-0B03CC4AA462`、flow `384`、PID `13911` |

999はProxymanの内部エラーで、Zoom APIのレスポンスコードではありません。失敗理由をTLS pinningと断定する根拠はありません。認証・参加リクエストの内容は取得できていません。Chromeからの公式ドキュメント閲覧通信はサンプルの証跡に含めていません。

## 認証情報なしでのHTTP到達確認

`https://zoom.us/api/v1/wc/info`へ空のフォームを1回POSTしました。HTTPステータスは200で、JSONは`status=false`、`errorCode=-1`、`errorMessage="500 Internal Server Error"`、`result=null`でした。認証済みの会議情報取得成功は確認していません。この拒否レスポンスの形をテストに使用しています。

## 未検証の範囲

待機室の入退室、SSO、登録必須会議、外部アカウントのZAK・OBF要件、自動再接続、Webinarの全操作、Zoom for Governmentは未検証です。現在の参加・退出の成功は、提供された会議の設定で確認したものです。

音声・映像・画面共有、鍵交換、メディア暗号化の実装はありません。native iOS SDKの内部プロトコルをそのまま移植したものではなく、Web側で観測した通信をSwiftで実装しています。

## 静的調査の再現

```sh
curl -L https://registry.npmjs.org/@zoom/meetingsdk/-/meetingsdk-6.10.5.tgz -o /tmp/zoom-meetingsdk-6.10.5.tgz
mkdir -p /tmp/zoom-meetingsdk-6.10.5
tar -xzf /tmp/zoom-meetingsdk-6.10.5.tgz -C /tmp/zoom-meetingsdk-6.10.5
python3 Scripts/inspect_web_sdk.py /tmp/zoom-meetingsdk-6.10.5/package/dist/zoom-meeting-6.10.5.min.js
```

スクリプトは入力ハッシュを照合してから検索位置を返します。native iOSでの実行互換性を検証するものではありません。

## ローカル検証結果

macOS arm64、Swift 6.4.4で`python3 Scripts/test_loopback.py`を実行し、26テストが成功しました。JWTのclaims・署名・改ざん、認証フォーム、RWC解決、参加拒否、並行送信の順序、キャンセル、期限、不正JSON、退出理由を検証しています。`swift format lint -r -p -s Sources Tests`も成功しました。LinuxとiOS上での実会議への接続は未検証です。

`ZoomAPI`ターゲットのiOS 27.0 arm64 Simulator向けクロスビルドも成功しました。

```sh
swift build --target ZoomAPI --triple arm64-apple-ios27.0-simulator --sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)"
```
