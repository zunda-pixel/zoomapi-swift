# zoomapi-swift

公式SDKに依存せず、Zoom会議の通信をSwiftで実装する研究ライブラリです。UIは含みません。

JWT生成、会議情報の認証、接続先の解決、会議への参加と退出をSwiftで実装しています。提供されたテスト会議で、参加応答、heartbeat応答、正常退出通知を確認しました。音声・映像・画面共有は開始しません。

## 実装状況

| API | 実装 | 検証範囲 |
| --- | --- | --- |
| `MeetingJWT.sign` | JWTKitによるHS256署名、Zoomのcross-platform claims | 署名検証・改ざん検出・実サーバーでの認証 |
| `MeetingClient.authenticate` | JWT生成と`/api/v1/wc/info`へのフォームPOST | 提供された会議で認証成功 |
| `MeetingClient.resolveMeeting` | 地域別RWC ping、認証付きRWG接続先の解決 | 実サーバーでHTTP 200とWebSocket 101を確認 |
| `MeetingClient.join` | READY待機、4301送信、4098の成功判定 | 実サーバーの`res=0`を確認 |
| `MeetingSession.leave` | 4103送信、退出応答または正常終了通知の待機 | 実サーバーの7939・reason=1を確認 |
| `RWGConnection` | WebSocket送受信、連番、送信の直列化、キャンセル、切断 | ローカル・実サーバー |
| 待機室・SSO・自動再接続 | 未実装 | 未検証 |
| 音声・映像・画面共有 | 未実装 | 未検証 |

## 設計

[`firebase-swift`](https://github.com/zunda-pixel/firebase-swift)を参考に、`Client`は`HTTPClientProtocol`を受け取る`Sendable`な値型です。操作はextensionでファイルごとに分けています。`MeetingClient`は`Client`のtypealiasです。

`RWGConnection`はWebSocketとシーケンス番号を接続単位のactorで所有し、並行するsendを順番に送ります。複数のreceiveを同時に実行するとエラーになります。`MeetingSession`が受信、15秒周期のheartbeat、参加・退出の期限を管理します。I/Oエラー、デコードエラー、キャンセルは接続を終了します。

HTTPの非2xxは`CommunicationError.httpStatus`です。HTTP 200でZoomが拒否した場合は`MeetingInfoResponse.status`と`errorCode`を確認します。デコードエラーと通信エラーはそのまま呼び出し元に返します。

## 利用例

```swift
import Foundation
import ZoomAPI

let client = MeetingClient(httpClient: URLSession.shared)
let credentials = try MeetingJWT(
    clientID: clientID,
    clientSecret: clientSecret
)
let request = MeetingJoinRequest(
    meetingNumber: meetingNumber,
    displayName: "Swift participant",
    password: password
)
let session = try await client.join(request, credentials: credentials)
// joinはサーバーの成功応答を受け取ってから返ります。
try await session.leave()
```

Client Secretは、信頼できるサーバーやローカルの検証ホストで保持してください。JWTは`appKey`、`mn`、`role`、`iat`、`exp`、`tokenExp`を含みます。有効期間は既定2時間、指定範囲は30分から48時間です。HS256用のSecretは32バイト以上が必要です。

`password`はフォーム用にエンコードされ、認証後はサーバーが返した`passWord`を参加処理に使用します。検証した招待URLでは、`pwd`の値をそのまま認証要求に渡して参加できました。`pwd`を平文パスコードへローカルで復号する処理はありません。

`fetchMeetingInfo(fields:)`と`RWGConnection`は低水準APIです。通常は`MeetingClient.join`を使用してください。`MeetingSession.close()`は接続を閉じる操作で、サーバー確認済みの正常退出とは区別します。

HTTPSとWSSを使用します。ローカル検証用にループバック宛てのHTTPとWSも許可しています。

現在は商用Zoomの`zoom.us`ドメインと、調査対象のWeb SDK 6.10.5で確認したワイヤー形式を対象にしています。公式SDKのバイナリ、JavaScript、WASMは実行・リンクしません。すべての会議設定、Zoom for Government、native iOS SDKとの全機能互換性は未検証です。

## 検証

Swift 6.4以降を使用します。

```sh
swift test
swift format lint -r -p -s Sources Tests
python3 Scripts/test_loopback.py
```

`swift test`は外部接続なしのテストを実行します。ループバックのテストは`Scripts/test_loopback.py`から実行します。このスクリプトは一時サーバーを起動し、テスト後に停止します。Python 3が必要です。Zoomには接続しません。

## 実会議での検証

`ZoomProbe`は指定した会議へ参加し、既定2秒後に退出します。`ZOOM_CLIENT_ID`、`ZOOM_CLIENT_SECRET`、`ZOOM_MEETING_NUMBER`、`ZOOM_MEETING_PASSWORD`を環境変数へ設定して実行します。

```sh
swift run ZoomProbe
```

1Passwordを使う場合は、`ZOOM_1PASSWORD_ITEM`に項目名、`ZOOM_INVITATION_URL`に使用可能な会議URLを設定します。項目には`Client ID`と`Client Secret`というラベルのフィールドが必要です。スクリプトは値を子プロセスの環境へ渡し、ファイルやログへ出力しません。

```sh
python3 Scripts/run_live_probe.py
```

`ZOOM_HOLD_SECONDS=20`でheartbeatも検証できます。上限は300秒です。成功時は参加と退出の確認を表示し、失敗時は終了コード1、設定不足は2を返します。

出典と調査経緯は[通信調査記録](docs/protocol-research.md)、今回の実会議での証跡は[通信トレース](docs/live-signaling-trace.json)を参照してください。
