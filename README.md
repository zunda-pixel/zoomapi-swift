# zoomapi-swift

公式SDKに依存せず、Zoom会議の通信をSwiftで実装する研究ライブラリです。UIは含みません。

JWT生成、会議情報の認証、接続先の解決、会議への参加と退出をSwiftで実装しています。提供されたテスト会議で、参加応答、heartbeat応答、正常退出通知を確認しました。シグナリング参加の成功と、待機室からの入室許可は区別します。`ZoomMedia`はLinux・iOS・macOS共通のSwift WebRTC通信層と、BGRA映像・48kHz PCM音声のAPIを提供します。Linuxの実UDP接続と実Zoom会議でH.264映像・Opus音声の双方向復号を検証しました。

## 実装状況

| API | 実装 | 検証範囲 |
| --- | --- | --- |
| `MeetingJWT.sign` | JWTKitによるHS256署名、Zoomのcross-platform claims | 署名検証・改ざん検出・実サーバーでの認証 |
| `MeetingClient.authenticate` | JWT生成と`/api/v1/wc/info`へのフォームPOST | 提供された会議で認証成功 |
| `MeetingClient.resolveMeeting` | 地域別RWC ping、認証付きRWG接続先の解決 | 実サーバーでHTTP 200とWebSocket 101を確認 |
| `MeetingClient.join` | READY待機、4301送信、4098の成功判定 | 実サーバーの`res=0`を確認 |
| `MeetingSession.leave` | 4103送信、退出応答または正常終了通知の待機 | 実サーバーの7939・reason=1を確認 |
| `RWGConnection` | WebSocket送受信、連番、送信の直列化、キャンセル、切断 | ローカル・実サーバー |
| SSO・自動再接続 | 未実装 | 未検証 |
| 待機室の状態 | roster/7942の`bHold`、4370による入室、`waitForAdmission` | 実会議でホスト許可後に入室・ローカルで入室前のメディア操作を拒否 |
| 音声・映像 | `ZoomMedia`：SDP、ICE/DTLS/SRTP、BGRA・PCM入出力、Appleのカメラ・マイク | Linuxの実会議3クライアントで6方向の映像復号・音声波形一致。移行後の実機カメラ・マイクは未検証 |
| 画面共有 | 未実装 | 未検証 |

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

### ZoomExampleアプリ

`ZoomExample.xcodeproj`をXcodeで開き、`ZoomExample`スキームを実行します。プロジェクトは同じディレクトリのローカルパッケージ（`ZoomAPI`・`ZoomMedia`）を参照します。

1. Client ID、Client Secret、会議ID、パスコード、表示名を入力します。招待URLから会議情報を取り込むこともできます。
2. 「会議に参加」を押すと全画面の会議画面を表示します。待機室では「待機中」と表示し、ホストの許可を待ちます。
3. 下部ツールバーでカメラ・マイクのオン／オフを選びます。初期状態はオフです。待機中に選んだ設定は入室後に適用し、初回はOSの権限を要求します。
4. 入室許可後はメディアへ自動接続し、相手の映像を購読します。映像が届くまでは名前付きのアイコンを表示し、相手がカメラをオフにするとアイコンへ戻ります。自分以外の参加者を横スクロールで並べ、各タイルの左下に名前を表示します。参加者ごとに映像を同時受信し、画面外のタイルも購読を維持します。横スクロールは表示位置だけを変えます。Apple端末では受信音声をAVAudioEngineから再生します。
5. ナビゲーションツールバーの「退出」で会議を退出して画面を閉じます。接続準備中や待機中にも退出できます。

参加時にJWT生成、認証、接続先の解決を自動で実行します。入力画面はスクロールするとキーボードを閉じます。待機中もカメラをオンにすると端末内のプレビューを表示し、入室後に映像の送信を開始します。Client IDとClient Secretは`@AppStorage`で端末に保存・復元します。「保存した認証情報を消去」で削除できます。会議ID・パスコード・JWTは起動中のメモリだけに保持します。バックグラウンド移行時は接続を閉じます。

Debugビルドでは`--prefill-from-environment`起動引数を指定すると、`ZOOM_CLIENT_ID`、`ZOOM_CLIENT_SECRET`、`ZOOM_MEETING_NUMBER`、`ZOOM_MEETING_PASSWORD`を初期入力に使用できます。通常起動では保存済みのClient ID・Client Secretを復元し、会議情報は空欄です。

### コマンドライン

`liveMeetingJoinAndLeave`テストは指定した会議へ参加し、既定2秒後に退出します。明示的に`ZOOM_LIVE_TEST=1`を指定した場合だけ実行します。`ZOOM_CLIENT_ID`、`ZOOM_CLIENT_SECRET`、`ZOOM_MEETING_NUMBER`、`ZOOM_MEETING_PASSWORD`を環境変数へ設定して実行します。

```sh
ZOOM_LIVE_TEST=1 swift test --filter liveMeetingJoinAndLeave
```

1Passwordを使う場合は、`ZOOM_1PASSWORD_ITEM`に項目名、`ZOOM_INVITATION_URL`に使用可能な会議URLを設定します。項目には`Client ID`と`Client Secret`というラベルのフィールドが必要です。スクリプトは値を子プロセスの環境へ渡し、ファイルやログへ出力しません。

```sh
python3 Scripts/run_live_probe.py
```

`ZOOM_HOLD_SECONDS=20`でheartbeatも検証できます。上限は300秒です。成功時は参加と退出の確認を表示し、失敗時は終了コード1、設定不足は2を返します。

出典と調査経緯は[通信調査記録](docs/protocol-research.md)、今回の実会議での証跡は[通信トレース](docs/live-signaling-trace.json)を参照してください。

## メディア（実験中）

Zoom固有のシグナリングとICE・DTLS・SRTPはSwiftです。[1amageek/swift-webrtc](https://github.com/1amageek/swift-webrtc)にメディア専用接続の修正を加えた[fork](https://github.com/zunda-pixel/swift-webrtc/commit/8b647b8e7aed9d0b997d41fb7e2a20c21cf890ba)を固定し、UDPには[swift-nio-udp](https://github.com/1amageek/swift-nio-udp)を使います。コーデックはAppleではVideoToolbox／AVAudioConverter、Linuxではlibavcodec／libopusを使用します。旧stasel/WebRTCと公式Zoom SDKのバイナリ・JS・WASMはリンクしません。Linuxの準備とフレームAPIは[portable-media.md](docs/portable-media.md)を参照してください。

```swift
import ZoomMedia

let session = try await client.join(request, credentials: credentials, webRTCMedia: true)
try await session.waitForAdmission()
let media = try await MediaSession(meeting: session) // MainActor
try await media.connect()
try await media.startCamera()                       // 権限要求後に開始
try await media.setMicrophoneEnabled(true)
// フレームを直接入力する場合はsetVideoPublished(true)後にsendVideoFrame(frame)。
let ownID = try await session.ownUserID()
let remoteParticipants = await session.participants.values.filter { $0.id != ownID && $0.isVideoOn }
try await media.setVideoSubscriptions(Set(remoteParticipants.map(\.id)))
// remoteVideoFramesByParticipant[participantID]のBGRAを対応するタイルへ。
// 参加者やカメラ状態の更新時に購読集合も更新します。スクロールによる購読解除は不要。
// incomingAudioは48kHz PCM。Linuxでは呼び出し側で再生・処理します。
media.close()
try await session.leave()
```

`connect()`の成功はICE/DTLS接続の成立を示します。相手への到達やデコード成功を保証するものではありません。新しい通信層では、Linuxの3クライアントを実Zoom会議へ接続し、各クライアントが他の2人の映像と音声を同時に復号しました。6方向の映像で送信色が一致し、受信PCMでも相手の波形との一致を確認しました。[検証記録](docs/live-portable-media-trace.json)を参照してください。Apple側はビルドとローカルUDP検証が成功していますが、移行後の実機カメラ・マイクは未検証です。TURN、ICE再接続、輻輳制御、画面共有は未実装です。Linuxのカメラ取得・スピーカー再生は呼び出し側で用意します。

`ZOOM_MEDIA_ROUNDTRIP=1 python3 Scripts/run_live_probe.py`は、2人のテスト参加者を接続し、ホストの許可を待ってから合成映像で受信を検証します。カメラ・マイクは使用しません。両参加者で映像の色と復号数・受信PCMの波形を確認できなければ終了コード1を返します。実測とライブラリ選定は[メディア調査記録](docs/media-research.md)を参照してください。

複数映像の検証は`ZOOM_MULTI_VIDEO=1 ZOOM_MEDIA_ROUNDTRIP=1 python3 Scripts/run_live_probe.py`で実行できます。3人の参加者を入室許可すると、それぞれが他の2人の映像を同時に受信し、参加者別の色とフレーム数を検査します。[現在の通信層の検証記録](docs/live-portable-media-trace.json)も参照してください。
