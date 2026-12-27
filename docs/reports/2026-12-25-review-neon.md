`~/Developer/Interceptor` リポジトリ全体を読み取り専用で精査したレビュー結果を報告します。

---

## 第1部：機能評価・競合比較（10点満点採点）

### 前提とポジショニング
`Interceptor` は汎用 HTTP/HTTPS デバッグプロキシではなく、**「任天堂公式サービス（Splatoon 3 / Splatoon 2 / Smash World / Zelda Notes / NookLink）の特定 HTTPS ホストに限定したローカル MITM キャプチャ＆ゲーム認証トークン抽出ツール」**です。通信・証明書・SwiftData 永続化のコアエンジンは別パッケージ `Mudmouth` に委譲しており、本リポジトリは同意フロー・UI・トークン抽出・Keychain 保存を担う薄いアプリケーション層（アプリ＋拡張の Swift コード計約 1,100 行）で構成されています。

主要な iOS 競合（**Proxyman for iOS / Reqable / Charles Proxy for iOS / HTTP Catcher / Stream / Surge**）と比較して評価します。

### 観点別スコアと詳細評価

| # | 評価観点 | スコア | 一言サマリー |
|---|---|:---:|---|
| 1 | コア機能（キャプチャ・復号・検索・エクスポート） | **3.0 / 10** | 最低限の閲覧のみ。コピー・検索・フィルタ・非JSON表示・エクスポートが欠落 |
| 2 | 独自性・特化ユースケース価値 | **6.5 / 10** | 任天堂ゲームトークン自動抽出・JWTデコードは明確な差別化だが、対応範囲・使い勝手が未完 |
| 3 | UX / UI・導入ハードル | **4.5 / 10** | 同意カードUIとセットアップ導線は良好だが、未実装ロックUI・コピー不可・状態視認性が足を引っ張る |
| 4 | セキュリティ・プライバシー・App Store審査適合性 | **6.0 / 10** | Guideline 5.5 対策・Firebase排除・非同期Keychain化は誠実だが、トークン削除手段欠如や範囲不一致あり |
| 5 | 安定性・パフォーマンス・PacketTunnel制約対応 | **4.0 / 10** | 0.25秒ポーリングタイマー、メインスレッド全件スキャン、50MB上限対策の欠如が課題 |
| 6 | 開発基盤・保守性 | **4.5 / 10** | 日英対応・実機UIテストは意欲的だが、Lint未稼働・依存の二重登録・CI/Fastlaneに実害バグあり |
| 7 | **総合スコア** | **4.5 / 10** | **特化アプリとしての着眼点と審査対応の誠実さは光るが、実用ツール・本番運用基盤としては改善余地が大きい** |

---

#### 1. コア機能（キャプチャ・MITM/復号・プロトコル対応・フィルタリング・検索・エクスポート）— **3.0 / 10**
- **良い点**
  - ローカル `NEPacketTunnelProvider`＋`127.0.0.1:6836` HTTPS プロキシにより、対象ドメインのヘッダー・クエリ・Cookie・Set-Cookie・JSON ボディをオンデバイスで復号・閲覧できる。
  - `Runestone`＋`TreeSitterJSON` による行番号・シンタックスハイライト付き JSON ビューアを備えている。
- **悪い点（競合比較）**
  - **対象ドメインが完全固定**：Proxyman / Reqable / Stream / HTTP Catcher がワイルドカード含む柔軟な SSL Proxying ルールを編集できるのに対し、本アプリはハードコード固定（`ServerListView` の `+` ボタンは無効化）。しかも UI 上の 9 ホストと実際の `matchDomains`（5 ホスト）が食い違っている。
  - **検索・フィルタ・エクスポートが皆無**：URL/ステータス/メソッド/ボディ検索、HAR/cURL/Raw HTTP 書き出し、リクエスト再送（Repeat/Compose）、Rewrite/Mock、WebSocket 対応が一切ない。
  - **非 JSON ボディが閲覧不能**：HTML / Plain Text / GraphQL / Form / Binary レスポンスが存在しても UI に表示されない（`record.request.json` / `record.response.json` のみ分岐）。
  - **JSON ボディのコピーすらできない**：`CodeView` が `isSelectable = false` かつコピー/共有ボタンなし。デバッグ・調査ツールとして致命的。
  - **タイムスタンプ・サイズ・所要時間が非表示**：`RecordsView` に時刻表示がなく、順序も未保証のため同一パスへの複数通信を追跡しづらい。

#### 2. 独自性・特化ユースケース価値 — **6.5 / 10**
- **良い点**
  - 汎用プロキシ（Stream や Proxyman 等）ではユーザーが手動でドメインフィルタを設定し、大量の通信から `/api/bullet_tokens` や `iksm_session` / `super_smash_session` を探し出し、さらに JWT (`_gtoken` / `X-GameWebToken`) を別ツールでデコードする必要がある。本アプリはこれを自動抽出し、`GameWebToken` のペイロード（`membership.active`, `isChildRestricted`, `exp`, `iat`, `aud`, `sub`, `jti`）まで一覧化し、公式アプリへのディープリンク起動までワンストップで提供する点が明確な強み。
- **悪い点**
  - 抽出対応は Splatoon 3 / Splatoon 2 / Smash World の 3 タイトルのみ。`matchDomains` に含まれる Zelda Notes (`api.lp1.87abc152.srv.nintendo.net`) や NookLink (`web.sd.lp1.acbaa.srv.nintendo.net`) はトークン抽出ロジックが未実装。
  - トークンのワンタップコピー、有効期限の残り時間・期限切れインジケータ、JSON/環境変数形式エクスポートがなく、他ツール（戦績管理アプリ等）へ受け渡す肝心のラストワンマイルが弱い。

#### 3. UX / UI・導入ハードル — **4.5 / 10**
- **良い点**
  - 起動時同意画面（[DataUseConsentView.swift:1-122](./Interceptor/Views/DataUseConsentView.swift:1-122)）は SF Symbols カードデザイン・Dynamic Type（Accessibility XXXL・横画面対応）・明快な日英文章で非常に質が高い。
  - `Set Up Capture`（`FirstLaunchView`）で証明書ダウンロード→信頼設定→VPN 構成登録を段階的に案内しており、競合（特に Charles/Stream 等の英語中心ツール）に比べて日本語ユーザーの導入障壁を下げている。
  - 通知拒否や Nintendo アプリ未インストールでもセットアップを完了できるよう配慮されている。
- **悪い点**
  - **未実装ロック UI の大量残存**：`ServiceTokenView` 上部にロックアイコン付き無効化コントロールが 5 個並び、さらにローカライズ文言が逆転している（後述）。
  - **状態の可視性不足**：Proxyman for iOS のように「証明書信頼済みか」「VPN 構成済みか」「キャプチャ中か」をホーム上部で一目で確認できるステータスバーがない。
  - **詳細画面のコンテキスト欠如**：`RecordView` の `.navigationTitle` がコメントアウトされており、閲覧中のパス・HTTP メソッド・ステータスコードが分からない。

#### 4. セキュリティ・プライバシー・App Store 審査適合性 — **6.0 / 10**
- **良い点**
  - App Store Guideline 5.5 / 5.1.1 を意識し、起動時の強制同意ゲート（撤回で即ロック復帰）、Firebase / ATT / リモートプッシュの完全削除、ローカル通知ペイロードからの機密データ排除（`recordID` のみ）、`PrivacyInfo.xcprivacy` 整備、新規 Keychain 項目の `synchronizable(false)` 化、対象ドメイン限定を徹底している。競合の多くが汎用フルキャプチャゆえに審査難航・配信停止リスクを抱える中、誠実かつ透明性の高いアプローチ。
- **悪い点**
  - **保存済みトークン（Keychain）の削除機能がアプリ内に存在しない**（同意撤回でも Home の Clear でも消えない）。
  - `ServerListView` の表示ホスト（9 件）と実際の `matchDomains`（5 件）が不一致で、認証基盤 `accounts.nintendo.com` が `options` に残存。
  - 同意撤回時にローカル証明書サーバー（`X509Proxy` / `127.0.0.1:8888`）を明示停止していない。
  - 機密トークン画面に対する Face ID/Touch ID ロック、タスクスイッチャー時のプライバシーマスク、Universal Clipboard 漏洩防止（`.localOnly`＋期限付きコピー）がない。
  - `Interceptor.xcscheme` に `-FIRDebugEnabled` 等の Firebase 残骸が残存、未実装ロック UI が Guideline 2.1（未完成機能）指摘のリスクになる。

#### 5. 安定性・パフォーマンス・PacketTunnel 制約対応 — **4.0 / 10**
- **良い点**
  - 重複 Cookie・大文字小文字混在ヘッダー・不正 JWT・不正 JSON に対するクラッシュ防止と回帰テストを整備済み。
  - `matchDomains` により端末の全トラフィックをトンネルに通さず任天堂ドメインのみへ限定する設計自体は、NetworkExtension の負荷軽減として理にかなっている。
- **悪い点**
  - **`PacketTunnelProvider` で 0.25 秒間隔のポーリングタイマーが常時稼働**しており、バッテリー消費と CPU ウェイクアップが過剰。
  - iOS `NEPacketTunnelProvider` の厳格なメモリ上限（約 50MB）に対するメモリプレッシャー監視・ボディサイズ上限・履歴ローテーション策が見当たらない。
  - アプリがフォアグラウンドに戻るたび（`didBecomeActiveNotification`）に、メインスレッドで全ホスト分の全 `Record` を `fetchLimit` なしでフェッチ＋パース＋Keychain 上書きしており、履歴蓄積に伴いフリーズ・劣化が確実。
  - `RecordsView` の非決定的な並び順、`CodeView` の強参照キャプチャ、`VPNSetting` の状態同期・連打競合、`AppDelegate.tuberose` の起動直後 `nil` レースが残存。

#### 6. 開発基盤・保守性 — **4.5 / 10**
- **良い点**
  - String Catalog（`Localizable.xcstrings`）による日英完全対応。
  - シミュレータ UI テスト＋実機 VPN/Nintendo キャプチャ UI テスト＋詳細な審査・検証ドキュメント（`docs/app-review/`）を整備。
  - `PacketTunnel` ターゲットでは `SWIFT_STRICT_CONCURRENCY = complete` を有効化済み。
- **悪い点**
  - `.swiftlint.yml` 先頭行のタイポ（`xcluded:`）により設定破損、しかも CI で SwiftLint / SwiftFormat / commitlint が一切実行されない。
  - `../Mudmouth` の兄弟ディレクトリ前提（単独クローン不可）、`project.pbxproj` 内の `Mudmouth` 二重依存登録、未使用 `TreeSitterJavaScript*` のリンク、Deployment Target 不整合（17.0 vs 18.5）、メインターゲットでの Strict Concurrency 未有効化。
  - CI で `$HOME/.netrc` にトークンを書いたまま未削除、アクションが `@v4` と旧版。
  - Fastlane の `readonly: ENV["MATCH_FETCH_READ_ONLY_MODE"]` が常に truthy になるバグ、`# scan` 無効化、`fastlane/report.xml` コミット残骸。
  - Unit Test が 11 件のみで中核ロジック（トークン更新・Keychain・VPN 状態同期・ドメイン整合性）のカバレッジが薄い。

---

## 第2部：コードレビュー（重大度別）

### Critical

#### C-1. `PacketTunnelProvider.matchDomains` と `Tuberose.options`（UI表示）の不一致、および認証ドメインの残存
- **箇所**:
  - [PacketTunnel/PacketTunnelProvider.swift:48-55](./PacketTunnel/PacketTunnelProvider.swift:48-55)
  - [Interceptor/Classes/Tuberose.swift:22-38](./Interceptor/Classes/Tuberose.swift:22-38)
  - [Interceptor/Views/ServerListView.swift:17-19](./Interceptor/Views/ServerListView.swift:17-19)
- **問題の本質**:
  - `PacketTunnelProvider` が実際にプロキシする `matchDomains` は **5 ドメイン** なのに対し、`Tuberose.options` には **9 ドメイン** が定義されており、`ServerListView` はこの 9 ドメインを「SSL Proxying List」としてユーザーおよび App Review 審査官に提示している。
  - 差分 4 ドメイン（`api.accounts.nintendo.com`, `api-lp1.znc.srv.nintendo.net`, `api.lp1.usagi.srv.nintendo.net`, `accounts.nintendo.com`）は実際にはプロキシされないため UI 表示が虚偽状態にある（`docs/app-review/README.md:14` の自己チェック項目にも反する）。
  - さらに `accounts.nintendo.com`（パスワード・二段階認証コードを含む高リスク認証ドメイン）が `options` に残存しており、将来リストを統合した際に意図せずログイン資格情報を MITM するセキュリティリスクがある。
- **修正案**:
  - 対象ドメイン定義を `Mudmouth`（またはアプリ・拡張で共有する単一ソース）に一元化し、`matchDomains` と `Tuberose.options` を同一ソースから生成する。
  - トークン取得に不要な `accounts.nintendo.com` 等を `options` から削除し、単体テストで `matchDomains` と `options.map(\.host)` の完全一致を検証する。

#### C-2. `PacketTunnelProvider` の 0.25 秒間隔ポーリングタイマーによるバッテリー消費・スレッド競合
- **箇所**:
  - [PacketTunnel/PacketTunnelProvider.swift:13-38](./PacketTunnel/PacketTunnelProvider.swift:13-38)
- **問題の本質**:
  - `startTunnel` で `Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true)` を回し、VPN 稼働中は **毎秒 4 回** 永続的に `CaptureAuthorization.isGranted`（App Group `UserDefaults`）をポーリングしている。常駐する NetworkExtension での 250ms タイマーは CPU スリープを阻害し著しいバッテリー消費を引き起こす。
  - また、`consentMonitor` は非 isolated な `NEPacketTunnelProvider` サブクラスのプロパティでありながら `MainActor.run` ブロック内で読み書きしており、さらに `Task { await MITM.stopTunnel(); self?.cancelTunnelWithError(...) }` が `stopTunnel(with:)` と競合しうる。
- **修正案**:
  - 同意撤回通知は **Darwin Notification**（`CFNotificationCenterGetDarwinNotifyCenter`）または `NETunnelProviderSession.sendProviderMessage` / `handleAppMessage(_:completionHandler:)` でイベント駆動に変更し、ポーリングを廃止する（保険のチェックを残す場合でも数分間隔＋`tolerance` 設定）。
  - `consentMonitor` や終了処理の状態遷移を専用の Actor または `OSAllocatedUnfairLock` で排他制御し、二重停止を防ぐ。

---

### High

#### H-1. フォアグラウンド復帰ごとのメインスレッド全件フェッチ & トークン `expiresIn` 誤上書きバグ
- **箇所**:
  - [Interceptor/Classes/Tuberose.swift:84-99](./Interceptor/Classes/Tuberose.swift:84-99)
  - [Interceptor/Classes/Tuberose.swift:141-151](./Interceptor/Classes/Tuberose.swift:141-151)
  - [Interceptor/Structs/AccessToken.swift:36-42](./Interceptor/Structs/AccessToken.swift:36-42)
- **問題の本質**:
  1. `didBecomeActiveNotification()` のたびに `refreshTokensFromRecords()` が `@MainActor` で実行され、`options` の全 9 ホストについて **`fetchLimit` なしで全 `Record` を取得** し、ボディの JSON パースと JWT デコードまで同期実行している。履歴が増えるとフォアグラウンド復帰のたびに UI フリーズ・メモリスパイクを起こす。
  2. `AccessToken.init` は `expiresIn = Date(timeIntervalSinceNow: 60 * 60 * 2)` と**現在時刻基準**で有効期限を生成するため、`refreshTokensFromRecords()` が毎回古い `Record` を再処理するたびに期限切れトークンが「今から2時間有効」と書き換えられ、不要な Keychain 書き込みも毎回発生する。
  3. `didBecomeActiveNotification()` 内の `Task(priority: .background) { try await startVPNTunnel() }` は `@MainActor` 継承による優先度逆転を起こし、さらに `startVPNTunnel()` の例外が握り潰されユーザーに通知されない。
- **修正案**:
  - トークン抽出対象を実際に `token(from:)` が処理する 3 ホスト（および対応するパス）に限定し、`fetchLimit`（または前回処理済み `capturedAt` より新しいレコードのみ `predicate` で絞り込み）を適用する。重いフェッチ・パースは `@ModelActor` でバックグラウンド実行する。
  - `expiresIn` は `record.capturedAt.addingTimeInterval(60 * 60 * 2)`（または `gtoken.payload.exp`）基準にし、既存 Keychain のトークンと同一値なら書き込みをスキップする。
  - `startVPNTunnel()` の自動接続タスクは優先度指定を外し、失敗時はエラー状態を UI に伝播するかロギングする。

#### H-2. 起動直後の通知タップで `appDelegate.tuberose` が `nil` になるレースコンディション
- **箇所**:
  - [Interceptor/Interceptor.swift:7,12-14,26-30](./Interceptor/Interceptor.swift:7)
- **問題の本質**:
  - `appDelegate.tuberose = tuberose` が `WindowGroup` の `.onAppear` で代入されている。アプリが終了状態からローカル通知タップで起動された場合、`UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:)` が SwiftUI の `onAppear` より先に発火する可能性があり、その場合 `self.tuberose` が `nil` となり `setToken(response)` が黙ってスキップされる。
- **修正案**:
  - `Interceptor.init()` で `appDelegate.tuberose = tuberose` を設定するか、`AppDelegate` 内で `Tuberose.default` を直接参照する（あるいは `AppDelegate` が `Tuberose` を保持して `ContentView` へ渡す）。

#### H-3. 同意撤回時にローカル証明書 HTTP サーバー（`X509Proxy`）を停止していない、かつ Keychain トークン削除手段がない
- **箇所**:
  - [Interceptor/Classes/Tuberose.swift:66-72](./Interceptor/Classes/Tuberose.swift:66-72)
  - [Interceptor/Views/HomeView.swift:55-64](./Interceptor/Views/HomeView.swift:55-64)
  - [Interceptor/Components/TokenList.swift:14-39](./Interceptor/Components/TokenList.swift:14-39)
- **問題の本質**:
  - `withdrawCaptureConsent()` は VPN と通知を止めるが、`X509Proxy.default.stop()` を呼んでいない（[InterceptorTests.swift:161-162](./InterceptorTests/InterceptorTests.swift:161-162) ではテスト側が手動で `try proxy.stop()` を呼んでいる）。セットアップ画面等で証明書サーバーが開いたまま同意撤回されると、`http://127.0.0.1:8888` が開いたまま残留する恐れがある。
  - また、認証トークン（アカウント乗っ取り可能な機密情報）をアプリ内から削除する機能が存在しない。`HomeView` の Clear は `RecordGroup` のみ削除し、Keychain は永続的に残る。
- **修正案**:
  - `withdrawCaptureConsent()` に `try? X509Proxy.default.stop()` を追加する。
  - `TokenList`（または Settings → Privacy）に、Keychain の保存済みトークンを個別/一括削除できるアクションを追加し、`legacyKeychain` 側の削除オプションも検討する。

#### H-4. `CodeView` のコピー不可・`updateUIViewController` 空実装・`[self]` 強参照によるメモリ保持
- **箇所**:
  - [Interceptor/Views/CodeView.swift:25-26,45,54-60](./Interceptor/Views/CodeView.swift:25-26)
- **問題の本質**:
  1. `textView.isSelectable = false`（L45）かつツールバーのコピー/共有アクションがないため、ユーザーが JSON ボディを一切コピーできない。
  2. `updateUIViewController(_:context:)` が空（L25）のため、親 View から別レコードの `text` / `language` が渡されても表示が更新されない。
  3. `DispatchQueue.global(qos: .userInitiated).async { [self] in ... }`（L54）が `self` を強参照しており、大容量 JSON パース中に画面を閉じても `TextViewController` / `TextView` が解放されず、古い非同期処理の完了で競合する。
- **修正案**:
  - `textView.isSelectable = true` にし、コピー（`localOnly: true`＋有効期限付きペーストボード）と ShareLink ボタンをツールバーに追加する。
  - `TextViewController` に `update(text:language:)` メソッドとキャンセル可能な `Task`（`[weak self]`）を実装し、`updateUIViewController` から呼び出す。

#### H-5. `VPNSetting` の状態同期脆弱性と連打によるレースコンディション
- **箇所**:
  - [Interceptor/Components/VPNSetting.swift:16-59](./Interceptor/Components/VPNSetting.swift:16-59)
- **問題の本質**:
  - `@State private var isConnected` と `client.isConnected`（内部で `@Observable` な `Mudmouth.isConnected` を参照）が二重状態になっている。`VPNSetting` は `@Environment(Mudmouth.self)` を直接購読しておらず、`@EnvironmentObject` である `Tuberose` は `mudmouth.isConnected` の変化で `objectWillChange` を発火しないため、外部（iOS 設定アプリや `PacketTunnel` 異常終了）からの切断が UI に反映されないリスクがある。
  - トグル操作中に無効化（`isTransitioning`）しないため、連続タップで `startVPNTunnel` / `stopVPNTunnel` が並列競合する。
  - `stopVPNTunnel()` は非同期 void 処理のため、直後の `isConnected = client.isConnected` で古い接続状態を読み戻してスイッチが跳ね返る現象が起きうる。
- **修正案**:
  - `@Environment(Mudmouth.self) private var mudmouth` を直接参照して Single Source of Truth にするか、`Tuberose` 自体を `@Observable` へ移行し、`isUpdatingVPN` フラグで遷移中の二重操作を防ぐ（`docs/superpowers/plans/2026-10-04-review-fixes.md` の Task 4 で設計された `VPNConnectionState` の導入が未着手のまま残っている）。

#### H-6. `RecordsView` の並び順が非決定的（SwiftData リレーション配列の順序未保証）
- **箇所**:
  - [Interceptor/Views/RecordsView.swift:17](./Interceptor/Views/RecordsView.swift:17)
- **問題の本質**:
  - `ForEach(group.records.reversed(), ...)` としているが、SwiftData（SQLite バックエンド）の to-many リレーション配列 `group.records` は格納順を保証しない。アプリ再起動やフェッチのたびに表示順が入れ替わるバグになる。
- **修正案**:
  - `RecordsView` 内で `group.records.sorted(by: { $0.capturedAt > $1.capturedAt })` と明示ソートするか、`@Query` に `predicate: #Predicate<Record> { $0.request.host == host }` と `sort: \Record.capturedAt, order: .reverse` を指定して DB 側でソートする（ページング/遅延読み込みも効くため後者を推奨）。

#### H-7. 未実装ロック UI の残存とローカライズキー逆転バグ、および `"ENABLED"` / `"DISABLED"` の非ローカライズバグ
- **箇所**:
  - [Interceptor/Components/TokenList.swift:41-94,106-111](./Interceptor/Components/TokenList.swift:41-94)
  - [Interceptor/Localizable.xcstrings:525-539,635-649](./Interceptor/Localizable.xcstrings:525-539)
- **問題の本質**:
  1. `ServiceTokenView` に恒久的に `.disabled(true)` かつ鍵アイコン付きの未実装コントロール（「有効期限切れ処理」「連携先ウェブAPI」「URLスキーマ」「JavaScriptコード」）が残っており、App Review Guideline 2.1（未完成・プレースホルダー機能）および 2.5.2（任意 JS 実行の懸念）に抵触するリスクがある。
  2. `Localizable.xcstrings` でキーと値が完全に入れ替わっている：
     - `LABEL_REGENERATE_FROM_GAME_WEB_TOKEN` → `"Open App"` / `"アプリを開く"`（L635-649）
     - `LABEL_OPEN_APP_WHEN_TOKEN_EXPIRED` → `"Regenerate"` / `"再生成する"`（L525-539）
  3. [TokenList.swift:107,110](./Interceptor/Components/TokenList.swift:107) の `Text(token.gtoken.payload.membership.active ? "ENABLED" : "DISABLED")` は三項演算子の結果が `String` 型になるため、`Text(_: StringProtocol)` オーバーロードが選ばれ、**日本語環境でも生の `"ENABLED"` / `"DISABLED"` がそのまま表示される**。
- **修正案**:
  - 未実装の 2 セクション（L49-94）を本番ビルドから削除（または feature flag で完全に隠蔽）する。
  - L107, L110 を `Text(LocalizedStringKey(token.gtoken.payload.membership.active ? "ENABLED" : "DISABLED"))` に修正する。

---

### Medium

#### M-1. `HomeView` の履歴削除処理における優先度逆転・エラー握り潰し・`save()` 欠如
- **箇所**:
  - [Interceptor/Views/HomeView.swift:56-62](./Interceptor/Views/HomeView.swift:56-62)
- **問題の本質**:
  - `@MainActor` の `Button` アクションから `Task(priority: .background)` を起動して `modelContext.delete(model: RecordGroup.self)` を呼んでいるため、メインアクター上で `.background` 優先度が走る優先度逆転が発生する。また `try?` でエラーを完全に握り潰し、`modelContext.save()` も明示していない。
- **修正案**:
  - `Task(priority: .background)` を外し、同期（または `@ModelActor`）で `try modelContext.delete(model: RecordGroup.self); try modelContext.save()` を実行し、失敗時はアラートでユーザーに通知する。

#### M-2. `Keychain` の保護レベルとクリップボード・画面プライバシー保護の不足
- **箇所**:
  - [Interceptor/Classes/Tuberose.swift:44-47](./Interceptor/Classes/Tuberose.swift:44-47)
  - [Interceptor/Components/TokenList.swift:96-99](./Interceptor/Components/TokenList.swift:96-99)
  - [Interceptor/Views/RecordView.swift:27-30](./Interceptor/Views/RecordView.swift:27-30)
- **問題の本質**:
  - `Tuberose` の Keychain はフォアグラウンドのアプリプロセスからのみ読み書きするにもかかわらず `.afterFirstUnlockThisDeviceOnly` を指定している（端末ロック中も復号可能）。
  - `token.accessToken` や Cookie/Header に `.textSelection(.enabled)` を使っているため、ユーザーがコピーすると **Universal Clipboard 経由で他端末（iCloud 共有 Mac/iPad）へ機密トークンが自動転送**される。また、アプリスイッチャー遷移時の画面ブラー保護もない。
- **修正案**:
  - Keychain の `accessibility` を `.whenUnlockedThisDeviceOnly` に引き上げる。
  - トークン・機密値には専用のコピーボタンを設け、`UIPasteboard.general.setItems([[UTType.plainText.identifier: value]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])` でローカル限定かつ自動失効コピーにする。
  - `scenePhase != .active` 時にトークン・履歴画面へプライバシーオーバーレイを重ねる。

#### M-3. 強制アンラップ (`!`) の散在による潜在クラッシュ
- **箇所**:
  - [Interceptor/Classes/Tuberose.swift:44,47](./Interceptor/Classes/Tuberose.swift:44) (`Bundle.main.bundleIdentifier!`)
  - [Interceptor/Structs/AccessToken.swift:29](./Interceptor/Structs/AccessToken.swift:29) (`URL(string: ...)!`)
  - [Interceptor/Views/SettingsView.swift:32-34](./Interceptor/Views/SettingsView.swift:32-34) (`URL(string: ...)!` × 3)
  - [PacketTunnel/PacketTunnelProvider.swift:50-54](./PacketTunnel/PacketTunnelProvider.swift:50-54) (`URL(string: ...)!.host!` × 5)
- **問題の本質**:
  - 実行時前提が崩れた場合に回復不能なクラッシュを招く。特に `PacketTunnelProvider` は単なるホスト名配列で済む箇所に `swiftlint:disable:next force_unwrapping` まで書いて不要な `URL` 生成をしている。
- **修正案**:
  - `Bundle.main.bundleIdentifier ?? "jp.qleap.intrcptr"` のフォールバック、`AccessToken.url` を `URL?` に変更（`UIApplication.shared.open` 前にアンラップ）、`PacketTunnelProvider.matchDomains` は文字列リテラル配列に変更する。

#### M-4. `AccessToken.id` の衝突リスクと根拠なき `@unchecked Sendable`
- **箇所**:
  - [Interceptor/Structs/AccessToken.swift:12,24-26](./Interceptor/Structs/AccessToken.swift:12)
- **問題の本質**:
  - Keychain の一意キーは `host` なのに `Identifiable.id` は `gtoken.payload.aud` を返している。複数サービスが同一 `aud` を共有した場合に `ForEach(client.tokens)` で ID が衝突する。
  - `@unchecked Sendable` の安全性根拠が不明（`Mudmouth` 側の `ContentId` / `GameWebToken` を `Sendable` 準拠させるべき）。
- **修正案**:
  - `var id: String { host }` に変更して Keychain キーと一致させる。`Mudmouth` 側の型を `Sendable` 準拠させた上で `@unchecked` を外す。

#### M-5. `RecordView` の `ForEach(..., id: \.self)` 衝突と UI 欠損
- **箇所**:
  - [Interceptor/Views/RecordView.swift:24,43,71-79,104-112,137-143](./Interceptor/Views/RecordView.swift:24)
- **問題の本質**:
  - HTTP ヘッダー・クエリ・`Set-Cookie` には同一キー＆値が重複しうるため、`ForEach(items, id: \.self)` は SwiftUI の Identity 衝突を起こす。
  - リクエスト/レスポンスのボディ表示が `record.request.json` / `record.response.json` 限定で、テキスト・HTML・エラーレスポンス等が見られない。
  - `ToolbarItem(placement: .navigation)` に `Picker` を置き `.navigationTitle` をコメントアウトしているため、画面上部から対象パス・メソッド・ステータスが消えている。また L43 に未使用の `@State private var isExpanded: Bool = true` がある。
- **修正案**:
  - `ForEach(Array(items.enumerated()), id: \.offset)` 等で一意 ID を保証する。
  - `record.request.body` / `record.response.body` を UTF-8 テキスト（または Hex/サイズ表示）へフォールバック表示できるようにする。
  - `ToolbarItem(placement: .principal)` を用い、画面内にメソッド・ステータス・フル URL サマリーを表示する。

#### M-6. 非推奨 `NavigationView` と `.iOS(.v18)` 限定の `@_spi(Advanced)` Introspect ハック
- **箇所**:
  - [Interceptor/ContentView.swift:10,50-80](./Interceptor/ContentView.swift:10)
  - ほか 6 ファイルの `@_spi(Advanced) import SwiftUIIntrospect`
- **問題の本質**:
  - Deployment Target が iOS 17.0 なのに非推奨の `NavigationView` を使用している。
  - [ContentView.swift:76](./Interceptor/ContentView.swift:76) の `.introspect(.tabView, on: .iOS(.v18), ...)` が **`.v18` 単一バージョン指定**（`.v18...` ではない）のため、iOS 26.x（CI/実機検証環境）では完全に無効になっている。
- **修正案**:
  - `NavigationStack`（iPad 対応が必要なら `NavigationSplitView`）へ移行し、`@_spi(Advanced)` 依存を排除する。`TabView` の Introspect が本当に必要なら対象バージョン範囲（`.iOS(.v18...)`）と OS バージョン別挙動を見直す。

#### M-7. CI/CD（`.github/workflows/ios.yml`）・Lint（`.swiftlint.yml`）・Fastlane の実害バグとセキュリティ不備
- **箇所**:
  - [.swiftlint.yml:1](./.swiftlint.yml:1)
  - [.github/workflows/ios.yml:19,27,32,39-48,61-66,104](./.github/workflows/ios.yml:39-48)
  - [fastlane/Fastfile:26-29,47](./fastlane/Fastfile:26-29)
- **問題の本質**:
  1. **`.swiftlint.yml` L1 が `xcluded:` とタイポ**しており、除外パスが効かず SwiftLint が設定警告を出す状態。しかも CI に SwiftLint / SwiftFormat / commitlint ステップ自体が存在しない。
  2. **`.github/workflows/ios.yml` L39-48**: `QUANTUMLEAP_READ_TOKEN` を `$HOME/.netrc` に書き出したまま、終了時（`if: always()`）の削除クリーンアップがない。さらに作成したシミュレータ（L61）の削除も行っておらず、アクションも `actions/checkout@v4`・`actions/upload-artifact@v4` と古い。
  3. **`fastlane/Fastfile` L47**: `readonly: ENV["MATCH_FETCH_READ_ONLY_MODE"]` は Ruby で文字列を渡しているため、**`"false"` を設定しても truthy（`true` 扱い）になるバグ**がある。
  4. **`fastlane/Fastfile` L26, L29**: `# scan` がコメントアウトされテスト無しで TestFlight 送信でき、`match` でプロファイル取得しつつ `build_app` に `-allowProvisioningUpdates` を渡しているため署名戦略が矛盾している。
- **修正案**:
  - `.swiftlint.yml` L1 を `excluded:` に修正し、CI に SwiftLint / SwiftFormat / commitlint / 400行チェックを導入する（`integration.yaml` と `deployment.yaml` の分離を推奨）。
  - CI の認証は `$HOME/.netrc` 永続書き出しをやめ、ジョブスコープの `GIT_CONFIG_COUNT` / `GIT_CONFIG_KEY_n` / `GIT_CONFIG_VALUE_n`（または `if: always()` で必ず破棄する `$RUNNER_TEMP` 配下）へ切り替え、シミュレータも `if: always()` で `xcrun simctl delete` する。アクションを最新メジャーへ更新する。
  - `Fastfile` L47 を `readonly: ENV["MATCH_FETCH_READ_ONLY_MODE"] == "true"` に修正し、`-allowProvisioningUpdates` を外してテスト (`scan`) を有効化する。

#### M-8. Xcode プロジェクト設定・依存関係・スキームの不備
- **箇所**:
  - [Interceptor.xcodeproj/project.pbxproj:10-17,118-125,204-213,514,524,570,714,725,825-828,858-866](./Interceptor.xcodeproj/project.pbxproj:10-17)
  - [Interceptor.xcodeproj/xcshareddata/xcschemes/Interceptor.xcscheme:78-87](./Interceptor.xcodeproj/xcshareddata/xcschemes/Interceptor.xcscheme:78-87)
- **問題の本質**:
  1. `Interceptor` ターゲットに **`Mudmouth` が二重登録**されており、しかも `XCSwiftPackageProductDependency` の `package` 参照が欠落している（L858-866）。
  2. `../Mudmouth` のローカル相対パス参照のため単独クローンでビルドできず、CI と README で SHA を二重管理している。
  3. 未使用の `TreeSitterJavaScript` / `TreeSitterJavaScriptQueries` / `TreeSitterJavaScriptRunestone` がリンクされておりアプリサイズを増加させている。
  4. `Interceptor.xcscheme` に Firebase 削除後も `-FIRDebugEnabled`・`-FIRAnalyticsDebugEnabled` が有効なまま残存（L78-87）。
  5. `SWIFT_STRICT_CONCURRENCY = complete` が `PacketTunnel` のみで、`Interceptor` メインターゲットでは未設定（かつ全ターゲット `SWIFT_VERSION = 5.0`）。
  6. `IPHONEOS_DEPLOYMENT_TARGET` がプロジェクト 18.5 / アプリ・拡張 17.0 / テスト 18.5 と不統一。
  7. `PacketTunnel` ターゲットに無意味な `INFOPLIST_KEY_UILaunchStoryboardName = LaunchScreen` がある（L714, L743）。
- **修正案**:
  - 重複した `Mudmouth` 参照と未使用の `TreeSitterJavaScript*` を削除し、`Mudmouth` はリモート SPM URL＋リビジョン/タグ固定へ移行する（開発時のみローカルオーバーライド）。
  - `Interceptor.xcscheme` から `-FIR*` 引数を削除し、`Interceptor` ターゲットにも `SWIFT_STRICT_CONCURRENCY = complete` を設定し、`PacketTunnel` の `UILaunchStoryboardName` を削除する。

---

### Low

#### L-1. デッドコード・未使用 import・未使用ローカライズキー・別アプリ痕跡
- **箇所**:
  - [Interceptor/Classes/Tuberose.swift:158-204](./Interceptor/Classes/Tuberose.swift:158-204): 本番コードから参照されていない拡張が大量に残存（特に L195-203 の旧 Base64 通知用 `data(forKey:)` は完全な遺物。L165 の `as? String` 冗長キャスト、L189-191 の大文字小文字区別ヘッダー検索）。
  - [Interceptor/Views/HomeView.swift:9,13](./Interceptor/Views/HomeView.swift:9) (`CoreData`, `SwiftyLogger`), [Interceptor/ContentView.swift:11](./Interceptor/ContentView.swift:11) (`SwiftyLogger`), [PacketTunnel/PacketTunnelProvider.swift:10,43](./PacketTunnel/PacketTunnelProvider.swift:10) (`SwiftyLogger` 未使用＆`NSLog` 残存), [Interceptor/Views/CodeView.swift:11-14](./Interceptor/Views/CodeView.swift:11-14) (`TreeSitterJavaScript*` 等)。
  - [Interceptor/Components/TokenList.swift:112-135](./Interceptor/Components/TokenList.swift:112-135): `NSLocalizedString` で `bundle: .main` の指定有無が不統一（`.swiftlint.yml` の `nslocalizedstring_require_bundle` 違反）。
  - [Interceptor/Localizable.xcstrings:19-135,910-954](./Interceptor/Localizable.xcstrings:19-135): 旧同意 UI の未使用キー 9 件が残存。一方 [VPNSetting.swift:62](./Interceptor/Components/VPNSetting.swift:62) の `"OK"` は未登録。
  - [Interceptor/en.lproj/InfoPlist.strings:1-8](./Interceptor/en.lproj/InfoPlist.strings:1-8) / [Interceptor/ja.lproj/InfoPlist.strings:1-8](./Interceptor/ja.lproj/InfoPlist.strings:1-8): 中身が空で別アプリ `QRReader` のヘッダーが残存。
  - [fastlane/report.xml](./fastlane/report.xml) が Git 追跡されたまま。
  - [fastlane/Appfile:2-5](./fastlane/Appfile:2-5) に Apple ID / Team ID が直書き。

#### L-2. テスト不足・UI テストの肥大化とテンプレート残骸
- **箇所**:
  - [InterceptorTests/InterceptorTests.swift:1-187](./InterceptorTests/InterceptorTests.swift:1-187)
  - [InterceptorUITests/InterceptorUITests.swift:26-32,456-462](./InterceptorUITests/InterceptorUITests.swift:26-32)
- **問題の本質**:
  - Unit Test は 11 件のみで、`refreshTokensFromRecords()` の最新優先・既存トークン保護、`setToken` の古い通知無視、`legacyKeychain` マイグレーション、`withdrawCaptureConsent` の副作用（VPN・X509Proxy・通知停止）、`VPNSetting` の状態同期・失敗時リカバリ、`matchDomains` と `options` の一致が未テスト。
  - `InterceptorUITests.swift` は 464 行と肥大化しており、空のテンプレート `testExample()`（L26-32）やベースライン未設定で毎回 5 回起動する `testLaunchPerformance()`（L456-462）が残っている。
- **修正案**:
  - 上記コアロジックの Unit Test を追加し、`InterceptorUITests.swift` はシナリオ別に分割（各ファイル 400 行以下）した上で `testExample()` を削除する。

---

## 最優先で着手すべき改善アクション Top 5

1. **`matchDomains` と `Tuberose.options`（UI 表示）の単一ソース化＋`accounts.nintendo.com` 除外**
   - [PacketTunnelProvider.swift:48-55](./PacketTunnel/PacketTunnelProvider.swift:48-55) と [Tuberose.swift:22-38](./Interceptor/Classes/Tuberose.swift:22-38) の 5 件 vs 9 件の乖離を解消し、App Review での説明整合性とセキュリティ境界（認証基盤ホストを MITM しない）を保証する。
2. **`PacketTunnelProvider` の 0.25 秒ポーリング廃止と同意撤回時の `X509Proxy` 停止＋トークン削除機能追加**
   - [PacketTunnelProvider.swift:24-31](./PacketTunnel/PacketTunnelProvider.swift:24-31) を Darwin Notification / `handleAppMessage` 駆動に置換してバッテリー消費と競合を解消。あわせて `withdrawCaptureConsent()` で `X509Proxy.default.stop()` を呼び出し、アプリ内から Keychain 保存トークンを削除できる導線を設ける。
3. **`Tuberose.refreshTokensFromRecords()` のパフォーマンス改善と `AccessToken.expiresIn` / `AppDelegate` レース修正**
   - [Tuberose.swift:84-99](./Interceptor/Classes/Tuberose.swift:84-99) のメインスレッド全件フェッチ・毎回 Keychain 上書きを差分取得＋バックグラウンド実行に改め、`expiresIn` を `record.capturedAt` 基準に修正。[Interceptor.swift:30](./Interceptor/Interceptor.swift:30) の通知起動時 `nil` レースと [RecordsView.swift:17](./Interceptor/Views/RecordsView.swift:17) の非決定ソートも同時に修正する。
4. **実用性と審査適合性を阻む UI 欠陥の一掃（コピー可能化・未実装ロック UI 除去・翻訳バグ修正・VPN 状態同期）**
   - [CodeView.swift:45,54](./Interceptor/Views/CodeView.swift:45) のコピー対応（`.localOnly`＋有効期限付き）・`updateUIViewController`・`[weak self]` 化と非 JSON ボディ表示対応、[TokenList.swift:41-94,107-110](./Interceptor/Components/TokenList.swift:41-94) の未実装ロック UI 除去＋`"ENABLED"`/`"DISABLED"` ローカライズ修正、[VPNSetting.swift:16-59](./Interceptor/Components/VPNSetting.swift:16-59) の単一状態ソース化を実施する。
5. **CI/CD・プロジェクト設定・Fastlane の健全化**
   - [.swiftlint.yml:1](./.swiftlint.yml:1) のタイポ修正と CI への Lint/Format/Commitlint 導入、[.github/workflows/ios.yml:39-48](./.github/workflows/ios.yml:39-48) の `$HOME/.netrc` 汚染解消とアクション更新、[Fastfile:47](./fastlane/Fastfile:47) の `readonly` 真偽値バグ修正、[project.pbxproj](./Interceptor.xcodeproj/project.pbxproj:10-17) の二重 `Mudmouth`・未使用 `TreeSitterJavaScript`・`Interceptor.xcscheme` の `-FIR*` 残骸整理を行う。
