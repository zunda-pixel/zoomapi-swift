> Backend update: the current implementation uses the portable transport described in [portable-media.md](portable-media.md). The stasel/WebRTC observations below are historical and are not verification of the replacement backend.

# メディア調査（2026-12-04 JST）

## 実会議での検証

2つの独立したSwiftクライアントで、JWT認証、待機室、ホストの入室許可、WebRTCメディア接続、双方向送受信、退出を実行した。公式Zoom SDKのバイナリ・JS・WASMはアプリで実行・リンクしていない。

| 指標 | 参加者1 | 参加者2 |
| --- | ---: | ---: |
| 映像エンコード | 297 frames | 297 frames |
| 相手の映像を復号 | 294 frames | 294 frames |
| 映像受信 | 10,214 bytes | 10,141 bytes |
| 音声受信 | 66,762 bytes | 65,844 bytes |
| 音声受信サンプル | 1,079,040 | 1,084,800 |
| jitter bufferから再生へ出力したサンプル | 1,074,240 | 1,080,000 |

映像は640×360の合成色パターン、音声は無音のRTP経路。カメラ・マイクのトラックは検証プローブから要求しない。これは生のカメラ・マイクの実機動作や、生PCMの取得を証明する検証ではない。統計はWebRTCの`inbound-rtp`/`outbound-rtp`による。[機密値を除いた計測記録](live-media-trace.json)も参照。

追加の実会議検証では、両側で296フレームを復号し、rendererで296フレームの色成分も確認した。送信源は合成色パターン。受信音声には会議内の他参加者も含まれうるため、無音だけを受信したとする検証ではない。ExampleもSimulator上で保存済み認証情報の復元、参加、入室許可、メディア接続、参加者選択、購読要求、退出を確認した。このUI検証時は相手のカメラ・マイクがオフだったため、受信フレーム数の検証は2クライアントのプローブで行った。

`ZOOM_MEDIA_ROUNDTRIP=1 python3 Scripts/run_live_probe.py`で再実行できる。両参加者の入室許可が必要。映像復号、音声受信、音声の再生サンプル数を両側で確認できなければ終了コード1を返す。

## 入室・URLエンコードで修正した点

- `4098/res=0`だけでは待機室への登録と会議本体への入室を区別できない。rosterまたは7942の`bHold`を保持し、許可前はメディア操作を拒否する。
- 新しい待機室フローを`clientCapsEx`のbit 1（値2）で宣言する。ホストの許可後の`7939/reason=5/subReason=1`には、同じWebSocketで4370を送る。その4098応答で会議側の接続IDとuserIDを更新する。ホスト側でもJoined (3)を確認した。
- Zoomはクエリ文字列の`+`を空白として解釈する。`URLComponents.queryItems`だけでは`+`が残るため、認証値を含む全クエリで`%2B`にする。新しい会議での`invalid parameters`はこの修正後に解消した。

## 観測したメディアのワイヤー形式

調査対象はWeb Meeting SDK 6.10.5の配布ファイル。読み取りと通信形式の調査に使用した。

- `/wc/media/<meeting>?type=v&cid=<connection>&mode=16`でメディア用WebSocketへ接続する。
- `32769`：SDP交換。bodyのtypeはoffer=1、answer=2、OK=3、BYE=4。`confID`は接続ID、`sessionID=2`、`peerID=0`、`msgID`で交換を対応させる。
- SDP encodingはplain=0、gzip/base64=1。展開後も1 MiBまでに制限する。
- メディアWebSocketの先頭4バイトが0のバイナリliveness probeをechoする。
- `12303`：映像購読、`subInfoList=[{id,size,bOn:false}]`。
- `12307`：カメラ可用性、`12297`：映像ミュート、`8193`：音声ミュート、`8203`：音声参加、`32776`：音声SSRCの記述。
- H.264の同一payload typeに方向別の異なる追加パラメーターが返る場合がある。Native WebRTCのBUNDLE検査に合わせて任意の制限値を揃える。profile・packetizationの不一致は拒否する。

制御要求の送出は、サーバーでの適用成功とは区別する。`MeetingSession.events`は単一consumer向けの256件バッファで、入室状態は`admission`に保持する。

## WebRTC実装の選定

[1amageek/swift-webrtc](https://github.com/1amageek/swift-webrtc)の3.0.0も確認した。Pure SwiftでDTLS/SRTPとH.264のRTP送受信を実装している。一方、公開[IMPLEMENTATION_STATUS.md](https://github.com/1amageek/swift-webrtc/blob/main/IMPLEMENTATION_STATUS.md)では、実UDP・外部WebRTCとの相互接続、NACK/PLI、pacing、ハードウェアcodec統合が未完了。Opusと端末の音声入出力も統合する必要がある。

今回の接続検証には[stasel/WebRTC 158.0.0](https://github.com/stasel/WebRTC/tree/158.0.0)を固定して使用した。これはupstream WebRTCのApple向け配布で、Zoom公式SDKではない。Pure Swift実装への置き換えはこの変更には含めない。

## 未検証・未実装

- 実機カメラ：iPhone Duoで映像取得・エンコード・MacのZoomへの送信を確認。初回権限許可、黒画面の再現条件、全端末・カメラ形式は未検証。実機マイク入力も未検証。
- 生PCMの入力・取り出し：未実装。受信音声は`RTCAudioTrack`とWebRTCの再生デバイスを使用する。
- 画面共有、TURNへの切り替え、ネットワーク切り替え、自動再接続：未実装。複数映像の動的m-line追加と参加者別の同時受信は下記の追加検証を参照。
- E2EE専用会議、その他の会議設定、全公式クライアントとの相互接続：未検証。

会議番号、招待URL、認証値、SDPのICE認証値、映像・音声データは記録に含めない。ExampleのClient IDとSecretはユーザーの指定により`@AppStorage`へ保存する。会議ID・パスコード・JWTは保存しない。

## 会議画面の追加検証

Simulatorの全画面UIで待機表示、待機中のカメラ・マイク設定変更、入室後の自動メディア接続と購読、ナビゲーションバーからの退出を確認した。公式macOS Zoomクライアントのカメラ映像がExampleに実際に表示されることも目視確認した。Simulatorにはカメラがないため、送信カメラ操作は利用不可エラーを表示する。待機中のオン設定は入室後に適用し、初期値はオフ。

## 実機カメラの黒画面調査

iPhone Duoでローカルプレビューと送信映像が黒いという報告を受け、カメラの取得数・動作／中断状態と送信統計を追加した。診断版の再起動後は845フレームを取得し、843フレームをエンコード、186,523 bytesを送信した。黒以外の画素を含むサンプルを57回確認し、Macの公式Zoomでも実際のカメラ映像を目視確認した。[機密値を除いた記録](live-camera-trace.json)を参照。

元の黒画面の原因は未確定。Device Hubはカメラ利用中の実機画面共有を不可と表示するが、これが元の黒画面の原因だったとする再現確認は取れていない。追加検証中に会議が終了した。

カメラ開始コールバックだけでは成功とせず、最初のフレームを待ってから送信をオンにする。5秒以内に取得できない場合やセッションが中断されている場合は、停止してエラーを返す。画像・音声データは診断に保存しない。Debugの`--camera-probe`は保存済み認証情報・環境変数の会議情報で参加し、入室後にカメラを開始する明示的な実機検証用引数。通常起動のカメラはオフ。

## 複数映像の同時受信

初期の映像受信m-lineを1本にした状態から、Zoomの`32770/type=7`（STREAM_REQUEST）で受信枠を追加し、ローカルofferと既存answerのテンプレートから追加のanswerセクションを構成する。`32769/type=8`（STREAM_STATUS）のcreated/deletedで結果を返す。user_id.node_id、mid、SSRCで参加者とトラックを対応付け、同じトラックを複数参加者のタイルへ使い回さない。WebRTCのmidとtransceiverの関係は[WebRTC仕様](https://www.w3.org/TR/webrtc/#rtcrtptransceiver-interface)も参照。調査対象のWeb SDKと同様に、再送された同じrequest indexではm-lineを追加し直さない。空のcreate/deleteがnullのケースを許容する。

3つの独立したSwiftクライアントから赤・緑・青の映像を送り、それぞれが他の2人の映像を同時に受信した。6通りの送受信で443〜444フレームを復号し、全フレームの色が対応する送信元と一致した。30フレームごとに全送受信のカウンター増加を検査し、同時進行する区間を15回確認した。長時間の再検証では各クライアントが合計2,685フレームを復号し、同時進行する区間を44回確認した。Exampleでも3色が別々の名前付きタイルに出ることを確認した。[機密値を除いた記録](live-multivideo-trace.json)を参照。

画面外でもRTCVideoRendererのカウンターを保持して受信を継続する。カウンターは画像を保存しない。Exampleはカメラがオンの全参加者を購読し、スクロールは表示位置だけを更新する。参加者名簿にない補助映像IDを、カメラ状態通知だけから新しい参加者として追加しない。

接続先によってjoin応答のuseWBVideo/useWBAudioがfalseになることがある。この場合、メディア接続を30秒待つのではなく、WebRTC非対応として退出要求を送り、認証結果で許可された別のRWC/RWG接続先へ切り替える。再試行は最大8回。
