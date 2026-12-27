# Interceptor 徹底レビュー

**総合 5.0 / 10**。任天堂サービスのトークン取得という特化用途では、よくできた個人開発ツールです。汎用キャプチャアプリとしては機能不足で、キャプチャエンジンの堅牢性と証明書の扱いにリリース前の修正が必要です。

最も急ぐのは、**依存パッケージの消失により、クリーンな環境でmasterの依存解決ができない**問題です（C-1）。

## 前提と範囲

- 対象は `master@371c677` です。リポジトリは変更していません。
- MITM本体は外部パッケージMudmouthにあるため、CI固定リビジョン `3c1468a` も読みました。以下 `Mudmouth:` は `../Mudmouth/Sources/Mudmouth/` を指します。
- `origin/develop` は119コミット先行し、PacketTunnelも書き換わっています。developは対象外なので、**一部の指摘は修正済みの可能性があります**。ただしC-1とH-7のswift-nioの固定は、developにも残っています。
- アプリのビルド、テスト実行、実機確認はしていません。推測を含む指摘には「要検証」と付けました。

---

# 第1部：機能評価・競合比較

## 競合との比較

| アプリ | 確認できた主な機能 | Interceptorとの差 |
|---|---|---|
| Proxyman iOS | Map Local、Breakpoint、Block List、スクリプト、SSL対象リスト。HARは第三者ミラーの情報 | 編集・モック・対象追加で大差 |
| Charles iOS | SSL Proxying、ホストのブロック、DNS偽装、本文の共有 | 任意ホストの対応と共有で劣る |
| Stream | HTTPS復号、HARを開いて再送 | 汎用性と再送で劣る |
| HTTP Catcher | リライト、WebSocket表示、再送、DNSマッピング、Hex表示 | プロトコルと編集で劣る |
| Surge 6 | HTTP/2・WebSocketの復号、仮想NICでのTCP/UDP取得、JSスクリプト | 製品の規模が異なる |
| Reqable | HTTP/2までのキャプチャ、HAR入出力、PC連携 | エクスポートと連携で劣る |

競合の情報はストア掲載文、公式ドキュメント、検索結果によるもので、実機比較はしていません。

## 採点

| 観点 | 点数 |
|---|---:|
| 1. コア機能 | **4.0** |
| 2. 独自性・特化価値 | **7.5** |
| 3. UX / UI・導入 | **5.5** |
| 4. セキュリティ・プライバシー・審査 | **5.0** |
| 5. 安定性・性能・Tunnel制約 | **4.5** |
| 6. 開発基盤・保守性 | **5.0** |
| **7. 総合** | **5.0** |

### 1. コア機能：4.0
- **良い点**
  - 端末単体でHTTPSを復号できます。
  - ヘッダー、クエリ、Cookie、JSONを分けて表示します。
  - CONNECT先を許可ホストの443番に限定しています。
- **悪い点**
  - 検索、フィルタ、HAR/cURL出力、共有、再送、編集がありません。
  - ホストは固定で、追加ボタンは無効です。
  - 本文はトップレベルがオブジェクトのJSONしか表示できません。
  - HTTP/2とWebSocketの解析に対応していません。
  - 接続に失敗した通信は履歴に残りません。

### 2. 独自性：7.5
- **良い点**
  - スプラトゥーン2/3とスマッシュブラザーズのトークンを自動抽出し、JWTの中身まで表示します。
  - 対象を絞っているので、汎用ツールより目的までの手順が短くなります。
- **悪い点**
  - 任天堂側の仕様変更や証明書ピンニングに価値が左右されます。
  - 再生成や外部サービス連携は、無効のプレースホルダーのままです。
  - Game Web Tokenの原文を表示もコピーもできません。

### 3. UX / UI：5.5
- **良い点**
  - 同意、証明書、信頼、VPNの順に案内します。
  - 同意の撤回、大きな文字サイズ、iPadを考慮しています。
  - アプリ本体の翻訳は83キーすべてに日英があります。
- **悪い点**
  - 本文を選択もコピーもできません。
  - VPNトグルが実際の状態とずれる可能性があります。
  - 「準備中」に見える無効項目が目立ちます。
  - 審査用と思われる長い同意文が、最初の画面の負担になっています。

### 4. セキュリティ・審査：5.0
- **良い点**
  - 同意がなければ動かないfail-closed設計で、バージョン管理もあります。
  - 新しい鍵とトークンは `ThisDeviceOnly` かつiCloud同期なしで保存します。
  - 通知には記録IDしか載せません。
  - Firebaseを除去し、プライバシーポリシーの説明も率直です。
- **悪い点**
  - サイト証明書がCA権限を持っています。
  - CA秘密鍵を画面に表示します。
  - トークンを削除する手段がありません。
  - 非公開のURLスキームを使っています。

### 5. 安定性：4.5
- **良い点**
  - 停止処理は世代番号で管理され、bind中の停止も考慮しています。
  - GlueHandlerにバックプレッシャーがあります。
  - 文書には、実機でのVPN停止・再起動とトークン取得の成功記録があります。
- **悪い点**
  - 本文のバッファに上限がありません。
  - Extension内でSwiftDataの `mainContext` を使っています。
  - 強制アンラップでTunnelごと落ちる経路があります。

### 6. 開発基盤：5.0
- **良い点**
  - 実質のあるUIテストと実機テスト、JWT・Cookieの異常系テストがあります。
  - CIは `Package.resolved` を厳守し、直近のmasterは成功しています（2026-10-23）。
- **悪い点**
  - 依存が消失しています（C-1）。
  - MITMパイプラインの自動テストがありません。
  - Lint、フォーマット、commitlintのCIゲートがありません。

---

# 第2部：コードレビュー

## Critical

### C-1. 依存パッケージが消失し、新規環境で依存解決できない
- **場所**：[Package.resolved:229-234](./Interceptor.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved:229)、`../Mudmouth/Package.swift:21`
- **問題**
  - `qtmleap/swifty-logger` は現在404です。
  - `SwiftyLogger` という別リポジトリが2026-12-17に作成されていますが、固定コミット `930ecd6` は存在しません。同名タグ `2.1.1` も別コミットです。
  - 最後のCI成功はこの作成より前です。手元ではSwiftPMのキャッシュで問題が隠れる可能性があります。
- **修正案**
  1. Mudmouthの依存URLを新リポジトリへ変更し、差分を確認して新しいタグを発行する。
  2. Interceptorの `Package.resolved` と、CI・READMEのMudmouthリビジョンを更新する。
  3. キャッシュのない環境で依存解決を確認する。

## High

### H-1. 表示・許可しているホストと、実際に中継するホストが違う
- **場所**：[PacketTunnelProvider.swift:52-58](./PacketTunnel/PacketTunnelProvider.swift:52)、[Tuberose.swift:23-39](./Interceptor/Classes/Tuberose.swift:23)、[ServerListView.swift:17](./Interceptor/Views/ServerListView.swift:17)
- **問題**
  - 一覧、証明書のSAN、CONNECT許可は9ホストですが、`matchDomains` は5ホストだけです。
  - 次の4つは「SSL Proxying List」に出るのに、通常はプロキシへ流れません：`api.accounts.nintendo.com`、`api-lp1.znc.srv.nintendo.net`、`api.lp1.usagi.srv.nintendo.net`、`accounts.nintendo.com`。
  - [審査準備文書:15](./docs/app-review/README.md:15)が求める一致確認にも反します。
- **修正案**：ホスト定義を1か所にまとめ、一覧、SAN、`matchDomains` をすべてそこから生成します。認証系ホストが不要なら、一覧と証明書からも外します。

### H-2. 大きな通信と履歴の蓄積でExtensionのメモリを圧迫する
- **場所**：`Mudmouth:Models/Record.swift:141-147,186-192`、`Mudmouth:Handlers/ProxyHandler.swift:42-44,66-71,77-89`
- **問題**
  - リクエストとレスポンスの本文を、上限なしでメモリに溜めます。`ByteBuffer`→`[UInt8]`→`Data` のコピーも発生します。
  - 保存は `mainContext` と `existing.records.append(record)` で行います。履歴が増えると関連レコードの読み込みも増える可能性があります（要計測）。
  - 履歴の件数、容量、期間に上限がありません。
- **修正案**
  - 保存する本文は1〜2MB程度で打ち切り、転送は続け、「省略」フラグを残す。
  - 専用の `ModelActor` を使い、`record.host = group` で関連付ける。
  - 件数・容量・日数による自動削除を入れる。

### H-3. Hostヘッダーがないリクエストで Tunnel が落ちる
- **場所**：`Mudmouth:Models/Record.swift:134`、呼び出し元 `Mudmouth:Handlers/ProxyHandler.swift:39`
- **問題**
  - `head.host!` は外部入力に対する強制アンラップです。
  - ポート6836はループバックで待ち受けるため、同じ端末の別アプリからも到達できます。許可ホストへCONNECTし、TLS確立後にHostなしの要求を送ると、Extensionがクラッシュします。
- **修正案**：検証済みのCONNECT先ホストを `ProxyHandler` に渡して使います。Hostの欠落や不一致は400で閉じます。

### H-4. サイト証明書がCA権限を持っている
- **場所**：`Mudmouth:Extensions/Certificate.swift:67-70,104-110`、`Mudmouth:Classes/Mudmouth.swift:173,185-188`
- **問題**
  - リーフ証明書に `isCertificateAuthority` と `keyCertSign` が付いています。その秘密鍵はVPNの開始オプションでExtensionへ渡ります。
  - この鍵が漏れると、ルートを信頼した端末に対して任意ドメインの証明書を発行できます。
  - ルートCAにもName Constraintsがありません。
- **修正案**
  - リーフは `notCertificateAuthority`、`digitalSignature`、`serverAuth` だけにする。
  - CAには `pathLen=0` と、対象ドメインに限定したName Constraintsを付ける。
  - 既存ユーザーにはCAの再生成と再インストールを案内する。

### H-5. CA秘密鍵を画面に表示している
- **場所**：`Mudmouth:Views/CertificateView.swift:51-55`
- **問題**：秘密鍵のDERを16進文字列で `Text` に渡しています。見た目は1行に省略されますが、画面共有やスクリーンショットで一部が漏れます。アクセシビリティ経由では全文が露出する可能性があります。
- **修正案**：この行を削除し、公開鍵のフィンガープリントだけを表示します。

### H-6. Keychainの一時的な読み取り失敗でCAを上書きする
- **場所**：`Mudmouth:Classes/Mudmouth.swift:246-271`
- **問題**
  - `try?` により、「項目がない」と「今は読めない」を区別していません。後者でも新しい鍵を作り、保存を試みます。
  - 鍵と証明書を別々に復元するので、組み合わせが食い違う可能性もあります。いずれもインストール済み証明書が使えなくなります。
- **修正案**：`errSecItemNotFound` のときだけ生成します。鍵と証明書は1項目にまとめ、読み込み時に公開鍵の一致を確認します。

### H-7. 既知の脆弱性を含むSwiftNIO系を使っている
- **場所**：[Package.resolved:175-189](./Interceptor.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved:175)
- **問題**

| パッケージ | 固定版 | 該当する勧告 |
|---|---|---|
| swift-nio | 2.86.0 | GHSA-r3rc-9hpw-54v9（範囲外書き込み）、GHSA-rj37-6j9x-74q6（HTTPヘッダー無制限によるDoS）。いずれも2.99.0以下が対象 |
| swift-nio-ssl | 2.33.0 | CVE-2026-43820（SANの範囲外読み取り）。2.37.2で修正 |

  HTTPデコーダーは外部入力を直接処理します。各脆弱性がこのアプリで実際に悪用できるかは未検証です。
- **修正案**：swift-nioは2.101.0以上、swift-nio-sslは2.37.2以上へ更新し、依存の脆弱性チェックをCIに加えます。

### H-8. 非公開の `App-prefs:` URLを使っている
- **場所**：`Mudmouth:Views/FirstLaunchView.swift:302,310`、`Mudmouth:Views/ConfigurationView.swift:108,117`
- **問題**：設定アプリ内の特定画面を開く非公開スキームで、審査ガイドライン2.5.1で却下される恐れがあります。OS更新で動かなくなる可能性もあります。
- **修正案**：手順を図で案内し、ボタンは公開APIの `UIApplication.openSettingsURLString` だけにします。

### H-9. 前面に戻るたび、全履歴をメインスレッドで処理する
- **場所**：[Tuberose.swift:89-105](./Interceptor/Classes/Tuberose.swift:89)、[Tuberose.swift:142-151](./Interceptor/Classes/Tuberose.swift:142)
- **問題**
  - 9ホストそれぞれの全レコードを上限なしで取得します。抽出に対応するのは3ホストだけです。
  - スプラトゥーン3では、トークンが見つかるまで各レスポンスをgzip展開・JSON解析します。履歴が増えるほど復帰時に固まりやすくなります。
- **修正案**：対応する3ホストだけを対象にし、`/api/bullet_tokens` などのパスと `fetchLimit` で絞ります。処理は `ModelActor` に移し、最後に処理した日時も保存します。

### H-10. 保存したトークンを削除できない
- **場所**：[Tuberose.swift:209-224](./Interceptor/Classes/Tuberose.swift:209)、[TokenList.swift:18-32](./Interceptor/Components/TokenList.swift:18)、[HomeView.swift:56-62](./Interceptor/Views/HomeView.swift:56)
- **問題**
  - Keychainのトークンを消す処理もUIもありません。同意の撤回、履歴の消去、アプリの削除でも残り得ることは、アプリ自身が説明しています。
  - 履歴のSQLiteにもCookieやトークンが平文の値で残ります。
- **修正案**：個別削除と「すべてのデータを削除」を追加し、対象に履歴、トークン、旧iCloudコピー、CA鍵を含めます。同意の撤回時にも削除を選べるようにします。

## Medium

### M-1. iOSの設定アプリからVPNを開始できない
- **場所**：[PacketTunnelProvider.swift:19-22](./PacketTunnel/PacketTunnelProvider.swift:19)、`Mudmouth:Actions/MITM.swift:86-91`
- **問題**：鍵と対象ホストを開始オプションだけで受け取るため、アプリ以外から起動すると必ず `invalidOptions` になります。また、リスナーの起動前にプロキシ設定を適用しています。
- **修正案**：対象ホストは `providerConfiguration`、鍵は共有Keychainグループに置きます。リスナーのbind成功後にネットワーク設定を適用します。

### M-2. VPNの状態表示と自動接続が不安定
- **場所**：[VPNSetting.swift:24-31](./Interceptor/Components/VPNSetting.swift:24)、[Tuberose.swift:147-150](./Interceptor/Classes/Tuberose.swift:147)、`Mudmouth:Classes/Mudmouth.swift:195-204,280-283,302-311`
- **問題**
  - 開始直後はまだ `.connecting` なので、トグルが一度オフに戻り得ます。
  - 自動接続は接続済みかを確認せず、毎回鍵の生成と設定の保存を行います。
  - manager読み込み後に状態を更新しないため、起動時の表示がずれる可能性があります（要検証）。
  - 自動接続と停止の失敗は画面に出ません。
- **修正案**：`NEVPNStatus` をそのまま公開し、接続中・切断中も表示します。接続済みなら開始せず、エラーは共通の状態として表示します。

### M-3. トークンの有効期限が毎回延びる
- **場所**：[AccessToken.swift:36-41](./Interceptor/Structs/AccessToken.swift:36)、[Tuberose.swift:97-101](./Interceptor/Classes/Tuberose.swift:97)
- **問題**：`expiresIn` は「現在から2時間後」です。古いレコードから再抽出するたびに、期限が先へ延びます。期限切れの表示もありません。
- **修正案**：`record.capturedAt` を基準に計算し、名前を `expiresAt` に変えて、一覧に残り時間と期限切れを表示します。

### M-4. 本文の表示範囲が狭く、コピーもできない
- **場所**：[CodeView.swift:48](./Interceptor/Views/CodeView.swift:48)、[RecordView.swift:73-82](./Interceptor/Views/RecordView.swift:73)、`Mudmouth:Models/Record.swift:232-247`
- **問題**
  - `isSelectable = false` で本文を選択できません。
  - 配列のJSON、テキスト、フォーム、画像は、リンク自体が表示されません。
  - 展開できる圧縮はgzipだけで、`br` や `deflate` は読めません。トークン抽出にも影響し得ます。
- **修正案**：本文の選択と共有を有効にします。配列JSON、テキスト、Hexの表示を加え、deflateとBrotliにも対応します。

### M-5. 複数のSet-Cookieが壊れて表示される
- **場所**：`Mudmouth:Models/Record.swift:195-211,260-267`
- **問題**：同名ヘッダーを `; ` で結合してから分解しています。`Path` や `Expires` がCookieとして表示され、複数Cookieの属性も上書きされます。ヘッダーの順序も失われます。
- **修正案**：ヘッダーを `[(name, value)]` の配列で保存し、Set-Cookieは1行ずつ解析します。

### M-6. 詳細画面が描画のたびにJSONを解析する
- **場所**：[RecordView.swift:73](./Interceptor/Views/RecordView.swift:73)、[RecordView.swift:104](./Interceptor/Views/RecordView.swift:104)
- **問題**：`body` の評価中に、gzip展開、解析、整形をメインスレッドで行います。
- **修正案**：`.task(id:)` からバックグラウンドで1回だけ処理し、結果を保持します。

### M-7. 履歴の新しい順が保証されない
- **場所**：[RecordsView.swift:19](./Interceptor/Views/RecordsView.swift:19)
- **問題**：SwiftDataの対多リレーションは順序を保証しません。macOSでの30件の小規模な再現では順序が保たれましたが、iOS 17や大量データでの保証にはなりません。
- **修正案**：`capturedAt` の降順で `@Query` を使い、件数を区切って読み込みます。

### M-8. 同意確認の負荷が高い
- **場所**：[PacketTunnelProvider.swift:24](./PacketTunnel/PacketTunnelProvider.swift:24)、`Mudmouth:Classes/CaptureAuthorization.swift:7-15`、`Mudmouth:Actions/MITM.swift:69-74`
- **問題**：0.25秒間隔のタイマーに加え、データ受信のたびに複数のハンドラーが `UserDefaults` を新しく生成します。
- **修正案**：`UserDefaults` を静的に保持し、撤回はDarwin通知か `sendProviderMessage` で伝えます。受信処理ではアトミックなフラグだけを確認します。

### M-9. 証明書の処理がメインスレッドを塞ぐ
- **場所**：`Mudmouth:Classes/Mudmouth.swift:302-305,328-363`、`Mudmouth:Actions/X509Proxy.swift:36-55`
- **問題**：アプリが有効になるたび、鍵の生成と信頼評価を同期実行します。証明書サーバーの起動も `.wait()` で待ちます。
- **修正案**：バックグラウンドのactorへ移します。信頼確認は設定画面と証明書画面でだけ行います。

### M-10. DBを開けないとアプリとExtensionの両方が落ちる
- **場所**：`Mudmouth:Models/ModelContainer.swift:16-19,34-39`
- **問題**：`fatalError` と `try!` を使い、明示的なスキーマ版と移行計画がありません。バックアップ除外の失敗も `try?` で隠れますが、同意文は「除外する」と断言しています。
- **修正案**：`VersionedSchema` と `SchemaMigrationPlan` を導入し、失敗時は復旧画面を出します。DB、WAL、SHMの除外状態はテストで確認します。

### M-11. 失敗した通信が履歴に残らない
- **場所**：`Mudmouth:Handlers/ConnectHandler.swift:107-116,178-181`、`Mudmouth:Handlers/ProxyHandler.swift:73-89,113`
- **問題**：記録するのは正常に完了した応答だけです。接続エラー、証明書ピンニング、途中切断の原因を利用者が追えません。上流の接続失敗には404を返しています。
- **修正案**：失敗状態と原因を持つレコードを保存し、CONNECTの失敗は502か504で返します。

### M-12. 審査情報に確認が必要な点がある
- **場所**：[project.pbxproj:583](./Interceptor.xcodeproj/project.pbxproj:583)、[TokenList.swift:52-105](./Interceptor/Components/TokenList.swift:52)
- **問題**
  - NIOSSL（BoringSSL）を同梱しながら `ITSAppUsesNonExemptEncryption = NO` としています。輸出規制の免除に該当するか確認が必要です。
  - 無効なトグルや入力欄は、未完成の機能と判断される恐れがあります。
  - 英語の `FOOTER_SERVICE_SETTING` は「取得結果を外部サービスへ送る」という趣旨で、「外部送信しない」という説明と矛盾して見えます。
- **修正案**：免除の根拠を文書化し、未実装のUIと文言をリリース版から外します。

### M-13. 最も危険な部分にテストがない
- **場所**：[InterceptorTests.swift:138-185](./InterceptorTests/InterceptorTests.swift:138)、[project.pbxproj:499](./Interceptor.xcodeproj/project.pbxproj:499)
- **問題**
  - Mudmouthに `Tests` がなく、CONNECT、TLS、並行接続、大容量、切断のテストがありません。
  - アプリの対象はiOS 17.0ですが、テストは18.5以上です。
  - 単体テストが本物のApp Groupの同意状態とポート8888を使います。
- **修正案**：`EmbeddedChannel` とローカルTLSサーバーで統合テストを作ります。H-1のホスト一致も単体テストで固定し、iOS 17でも実行します。

### M-14. CIの品質ゲートが機能していない
- **場所**：[ios.yml:27-116](./.github/workflows/ios.yml:27)、[.swiftlint.yml:1](./.swiftlint.yml:1)、[.lefthook.yaml:1-6](./.lefthook.yaml:1)
- **問題**
  - `excluded` が `xcluded` になっていて、除外設定が無効です。`anyobject_protocol` も現行版では無効なルールです。
  - ローカルではSwiftLintの警告が多数あり、SwiftFormatは18ファイル中10ファイルが不適合でした。
  - Lint、フォーマット、400行制限、commitlintがCIにありません。`InterceptorUITests.swift` は464行です。
  - ワークフロー名とActionsの版が、所有者の規約（`integration.yaml` / `deployment.yaml`、`checkout@v7` など）と違います。
- **修正案**：規約のテンプレートへ移行し、5つのゲートを必須チェックにします。

### M-15. FastlaneのリリースがCIで再現しにくい
- **場所**：[Fastfile:26-36](./fastlane/Fastfile:26)、[project.pbxproj:612-614](./Interceptor.xcodeproj/project.pbxproj:612)
- **問題**
  - matchでApp Store用プロファイルを取得しますが、プロジェクトは自動署名と `Apple Development` のままです。
  - `expire_previous_builds: true` は、新ビルドの検証前に旧TestFlightビルドを失効させます。
  - テストを実行せず、変更したビルド番号も戻しません。
- **修正案**：Releaseを手動署名にしてmatchのプロファイルを指定します。旧ビルドは残し、CI成功済みのコミットだけを配布します。

### M-16. 本番の不具合を調べる手段がない
- **場所**：[Interceptor.swift:8-10](./Interceptor/Interceptor.swift:8)、[PacketTunnelProvider.swift:11](./PacketTunnel/PacketTunnelProvider.swift:11)
- **問題**：`SwiftyLogger.configure()` の呼び出しが、アプリ、Extension、Mudmouthのどこにもありません。消失した旧版は確認できませんが、新リポジトリの同名タグの実装では、この呼び出しがないと出力先が登録されません。
- **修正案**：`os.Logger` かSwiftyLoggerを両プロセスで初期化します。ホスト名以外の通信内容は記録せず、機密値はprivacy指定で伏せます。

## Low

| ID | 場所 | 問題 | 修正案 |
|---|---|---|---|
| L-1 | `Mudmouth:Views/FirstLaunchView.swift:365` | `TITLE_SETUP_ERROR` をアプリ側の翻訳から探すため、キー名がそのまま出る | `Text(..., bundle: .module)` を使う |
| L-2 | `Mudmouth:Classes/CaptureAuthorization.swift:11` | エラーが `LocalizedError` ではなく、利用者に意味が伝わらない | 日英の `errorDescription` を実装 |
| L-3 | [CodeView.swift:26](./Interceptor/Views/CodeView.swift:26)、[CodeView.swift:58-63](./Interceptor/Views/CodeView.swift:58) | 内容の更新を反映せず、背景処理がUIオブジェクトを強参照する | 値だけを渡すキャンセル可能なTaskにし、更新処理を実装 |
| L-4 | [SettingsView.swift:25-27](./Interceptor/Views/SettingsView.swift:25) | 通知を一度拒否すると、ボタンを押しても反応がない | 権限状態を表示し、拒否済みなら設定を開く |
| L-5 | [PacketTunnelProvider.swift:59-63](./PacketTunnel/PacketTunnelProvider.swift:59) | `includedRoutes` の意図が不明で、`packetFlow` も読んでいない | `includedRoutes = []` を明示し、実機で確認 |
| L-6 | [ios.yml:48-49](./.github/workflows/ios.yml:48) | トークンを `~/.netrc` に書き、削除しない | ジョブ限定の `GIT_CONFIG_*` を使う |
| L-7 | [project.pbxproj:602](./Interceptor.xcodeproj/project.pbxproj:602)、[AccessToken.swift:12](./Interceptor/Structs/AccessToken.swift:12) | アプリ本体は厳格な並行性検査がなく、`@unchecked Sendable` で隠している | `ContentId` を `Sendable` にし、Swift 6モードへ移行 |
| L-8 | [Interceptor.swift:12-14](./Interceptor/Interceptor.swift:12) | 通知応答のasync処理が、メインスレッド以外で完了する可能性（要検証） | メソッドに `@MainActor` を明示 |
| L-9 | `Interceptor.xcodeproj/**/xcuserdata/`、[report.xml](./fastlane/report.xml:1) | 公開リポジトリに個人用の状態と生成物が入っている | Git管理から外す |
| L-10 | `Mudmouth:Handlers/NewConnectHandler.swift:15`、`Mudmouth:Classes/HTTP.swift:15-126` | 使っていない実装と、大量のコメントアウトがある | 削除 |
| L-11 | [Info.plist:8](./Interceptor/Info.plist:8) | 用途を確認できないURLスキームがある | 不要なら削除 |

**確認して問題なしとした点**：履歴の「消去」で子レコードが残る可能性を疑いましたが、macOSの再現コードではリクエストとレスポンスまで削除されました。ただし [HomeView.swift:60](./Interceptor/Views/HomeView.swift:60) は失敗を `try?` で隠すため、エラー表示は必要です。

---

# 最優先で着手すべき改善アクション Top 5

1. **ビルドを復旧し、依存を更新する**（C-1、H-7）：ロガーの参照先を直し、SwiftNIOとNIOSSLを修正版へ上げ、キャッシュなしで確認します。
2. **証明書と秘密鍵を安全にする**（H-4、H-5、H-6）：リーフからCA権限を外し、CAの対象ドメインを限定します。秘密鍵の表示と、意図しない再生成もなくします。
3. **PacketTunnelを落ちにくくする**（H-2、H-3、M-13）：本文と履歴に上限を設け、外部入力の強制アンラップをなくし、MITMの統合テストを加えます。
4. **ホスト定義を統一し、データを消せるようにする**（H-1、H-10）：表示と実際の動作を一致させ、トークンを含む全データの削除機能を付けます。
5. **審査リスクと基本UXを直す**（H-8、M-4、M-12）：非公開URLと未実装UIを外し、本文のコピー・共有、検索、cURL/HAR出力を追加します。

---

**参照した外部情報**
- 競合：[Proxyman App Store](https://apps.apple.com/us/app/proxyman-capture-https/id1551292695)、[Proxyman Docs](https://proxyman.com/docs/proxyman-ios/vpn-and-proxyman-certificate)、[Proxymanのリリースノート（第三者ミラー）](https://proxyman-capture-https-ios.apps112.com/)、[Charles](https://apps.apple.com/mx/app/charles-proxy/id1134218562?l=en)、[Stream](https://apps.apple.com/app/stream/id1312141691)、[HTTP Catcher](https://apps.apple.com/us/app/http-catcher/id1445874902)、[Surge 6](https://apps.apple.com/us/app/surge-6/id1442620678)、[Reqable](https://reqable.com/docs/introduction/)
- 脆弱性：[CVE-2026-43820](https://osv.dev/vulnerability/CVE-2026-43820)、[swift-nio-ssl advisories](https://github.com/apple/swift-nio-ssl/security/advisories)、[GHSA-r3rc-9hpw-54v9](https://github.com/advisories/GHSA-r3rc-9hpw-54v9)、[GHSA-rj37-6j9x-74q6](https://github.com/advisories/GHSA-rj37-6j9x-74q6)、[CVE-2026-43678（swift-nio 2.101.0で修正）](https://cvedato.com/cve/CVE-2026-43678)
