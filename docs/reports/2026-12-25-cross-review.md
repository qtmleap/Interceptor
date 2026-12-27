# Interceptor 3エージェント・クロスレビュー統合レポート

- **実施日**: 2026-12-25
- **対象リポジトリ**: `Interceptor`（`master@371c677`、Opus は外部依存 `Mudmouth@3c1468a` も併せて精査）
- **レビュー参加エージェント**:
  - **Neon** (`gemini-4-neon`, `thought_level: high`) — アプリ実装・Swift/SwiftUI・CI/Fastlane 細部精査 → [個別レポート](./2026-12-25-review-neon.md)
  - **Opus** (`claude-opus-5-6`, `effort: high`) — 依存解決・CVE・`Mudmouth` エンジン/証明書内部精査 → [個別レポート](./2026-12-25-review-opus.md)
  - **Astra** (`gpt-6.3-astra`, `reasoningEffort: high`) — Apple 技術制約（TN3120）・審査/プライバシー・データガバナンス精査 → [個別レポート](./2026-12-25-review-astra.md)

> [!NOTE]
> `origin/develop` は `master` より 119 コミット先行しており、`PacketTunnel` 周辺に書き換えが入っています（Opus 確認）。本レポートは `master@371c677` を基準としているため、一部指摘は `develop` で修正済みの可能性がありますが、依存消失（`swifty-logger` 404）や `swift-nio` 固定版などの問題は `develop` にも残存しています。

---

## エグゼクティブサマリー

- **3者平均総合スコア**: **4.8 / 10**（Neon: 4.5 / Opus: 5.0 / Astra: 5.0）
- **ポジショニング総評**:
  - 任天堂公式サービス（Splatoon 3 / Splatoon 2 / Smash World 等）の認証トークン取得・JWT デコードに特化したローカル HTTPS キャプチャツールとして、**独自性・特化ユースケース価値（平均 7.2 / 10）** は 3 者一致で高く評価された。
  - 一方、汎用デバッグプロキシ競合（Proxyman / Reqable / Charles / Stream / HTTP Catcher / Surge）と比べた **コア機能（平均 3.5 / 10）** はコピー・検索・フィルタ・エクスポート・非 JSON 表示が欠落しており実用面で大きく見劣りする。
  - さらに、**依存パッケージ消失によるクリーンビルド不能（Opus）**、**Apple TN3120 / Guideline 5.2.2 の構造的審査リスク（Astra）**、**ホスト定義不一致（5 vs 9）・証明書権限設計・同意撤回後のデータ削除不可・0.25 秒ポーリング・メインスレッド全件フェッチ（3者一致）** があり、**現状のままでの App Store 一般公開は非推奨**というのが 3 者共通の結論である。

---

## 第1部：機能評価・競合比較（10点満点クロス採点）

### 1. 3エージェント採点比較表

| # | 評価観点 | Neon | Opus | Astra | 3者平均 | 主な評価ポイント・差異の理由 |
|---|---|:---:|:---:|:---:|:---:|---|
| 1 | コア機能（キャプチャ・復号・検索・出力） | 3.0 | 4.0 | 3.5 | **3.5** | 全員低評価。コピー不可・検索/フィルタ/HAR/cURL 出力なし・非 JSON 非対応が致命的 |
| 2 | 独自性・特化ユースケース価値 | 6.5 | 7.5 | 7.5 | **7.2** | 全員最高点。任天堂トークン自動抽出＋JWT可視化は明確な差別化だが、外部仕様依存とラストワンマイル不足が課題 |
| 3 | UX / UI・導入ハードル | 4.5 | 5.5 | 5.5 | **5.2** | 同意カードUI・日英対応・セットアップ導線は高評価。未実装ロックUI・コピー不可・状態視認性が減点 |
| 4 | セキュリティ・プライバシー・審査適合性 | 6.0 | 5.0 | 3.0 | **4.7** | **最も評価が割れた項目**。Neon は審査対策の誠実さを評価、Opus は `Mudmouth` 証明書/秘密鍵欠陥を減点、Astra は TN3120・5.2.2・同意撤回後削除不可を重大視 |
| 5 | 安定性・パフォーマンス・Tunnel制約対応 | 4.0 | 4.5 | 4.5 | **4.3** | 0.25秒ポーリング、前面復帰時メインスレッド全件処理、本文無制限バッファ、強制アンラップが課題 |
| 6 | 開発基盤・保守性 | 4.5 | 5.0 | 6.0 | **5.2** | テスト・日英翻訳・実機検証記録は好評価。依存消失、Lint未稼働（タイポ含む）、CI規約未達、Fastlaneバグが減点 |
| 7 | **総合スコア** | **4.5** | **5.0** | **5.0** | **4.8** | **着眼点と誠実な改善履歴は有望だが、ビルド復旧・セキュリティ/審査対策・基本UX修正が先決** |

### 2. 競合製品と比較した「良い点（強み）」と「悪い点（弱み）」

比較対象：Proxyman for iOS / Charles Proxy for iOS / Stream / HTTP Catcher / Surge 6 / Reqable

#### 良い点（強み）
1. **明確な特化価値（目的までの最短距離）**: 汎用ツールでは手動ドメインフィルタ＋大量通信からの目視探索＋外部 JWT デコーダが必要な作業を、自動抽出・ペイロード可視化・公式アプリ起動までワンストップ化している。
2. **日本語ファースト＆分かりやすい同意・導入導線**: 5 枚のカードで構成された同意画面（Dynamic Type / 横画面配慮）、日英 83 キーの String Catalog、証明書→信頼→VPN の段階的セットアップは英語中心の競合より導入障壁が低い。
3. **プライバシー志向の設計努力**: Firebase / ATT の排除、通知ペイロードからの機密値排除（`recordID` のみ）、新規 Keychain 項目の `ThisDeviceOnly`＋iCloud 非同期化、同意バージョン管理と fail-closed 制御など、透明性を高める取り組みが確認できる。

#### 悪い点（弱み・競合との差）
1. **調査・デバッグの基本機能が欠落**: 本文のコピーすら不可（`CodeView` が `isSelectable = false`）、検索・フィルタなし、HAR/cURL/Raw 共有なし、JSON オブジェクト以外の本文（配列 JSON / HTML / テキスト / Form / Hex）非表示、通信時刻・サイズ・所要時間・失敗通信が非表示。
2. **拡張性・汎用性の欠如**: 対象ドメイン完全固定（追加ボタン無効）、HTTP/2・WebSocket 非対応、Map Local / Rewrite / Repeat / Breakpoint なし。特化対象内でも Zelda Notes / NookLink のトークン抽出やトークンのワンタップコピー・期限表示が未実装。
3. **機密保護・データ管理の不足**: Proxyman 等の生体認証ロックに相当する保護がなく、トークンやヘッダーが初期状態で平文表示される。さらにアプリ内から Keychain トークンを削除する手段がなく、同意撤回後は履歴削除のために再同意が必要になる。
4. **構造的な審査・継続提供リスク**: Apple TN3120（Packet Tunnel 内プロキシの非対応明記）や第三者サービス利用許諾（Guideline 5.2.2）、非公開 `App-prefs:` URL、未実装ロック UI（Guideline 2.1）が App Store 公開の障壁となっている。

---

## 第2部：コードレビュー統合（3者突き合わせ）

### A. 3エージェント全員が一致して指摘した重大課題（コンセンサス）

| # | 課題 | 該当箇所 | 問題の本質 | 統合修正案 |
|---|---|---|---|---|
| 1 | **対象ホスト定義の不一致（5件 vs 9件）と認証ホスト残存** | `PacketTunnel/PacketTunnelProvider.swift:48-58`<br>`Interceptor/Classes/Tuberose.swift:22-39`<br>`Interceptor/Views/ServerListView.swift:15-20` | `matchDomains` は 5 ホストなのに UI・SAN・許可リストは 9 ホスト。さらにログイン認証基盤 `accounts.nintendo.com` が残存し、UI/審査説明と実挙動が乖離。 | ホスト定義を 1 か所（共有定義）に単一ソース化し、`matchDomains` / UI / SAN を同一ソースから生成。不要な認証系ホストを除外し、一致検証の Unit Test を追加。 |
| 2 | **保存済みトークン削除手段の欠如＆同意撤回後のデータ管理** | `Interceptor/Classes/Tuberose.swift:42-48,66-76`<br>`Interceptor/Components/TokenList.swift:14-39`<br>`Interceptor/Views/HomeView.swift:48-68` | Keychain トークンを消す UI/処理がない。同意撤回後は Home/Settings が閉鎖され、履歴削除に再同意が必要。削除失敗も `try?` で握り潰される。 | 個別削除＆「全データ削除（履歴・トークン・旧iCloud同期分・CA鍵）」を実装し、**未同意画面からも実行可能**にする。削除結果と残件数を検証し失敗時はエラー表示。 |
| 3 | **前面復帰ごとのメインスレッド全件フェッチ＆`expiresIn` 誤延長** | `Interceptor/Classes/Tuberose.swift:84-105,141-151`<br>`Interceptor/Structs/AccessToken.swift:36-42` | フォアグラウンド復帰のたびに `@MainActor` で全 9 ホストの全履歴を上限なしで取得・展開・解析。さらに `Date(timeIntervalSinceNow: 7200)` のため毎回期限が延長され Keychain 上書きが走る。 | 抽出対象を対応 3 ホスト＋対象パス＋差分（最終処理時刻以降・`fetchLimit`）に限定し `@ModelActor` でバックグラウンド実行。期限は `record.capturedAt`（または JWT `exp`）基準に変更。 |
| 4 | **`PacketTunnelProvider` の 0.25 秒常時ポーリング** | `PacketTunnel/PacketTunnelProvider.swift:13-39` | 毎秒 4 回 `UserDefaults` を監視し続け、CPU ウェイクアップ・消費電力増大・終了処理競合・`UserDefaults` 再生成負荷を招く。 | Darwin Notification または `NETunnelProviderSession.sendProviderMessage` / `handleAppMessage` によるイベント駆動へ置換し、終了状態を排他制御。 |
| 5 | **`CodeView` のコピー不可・更新不能・強参照＆非 JSON 非対応** | `Interceptor/Views/CodeView.swift:25-26,45-63`<br>`Interceptor/Views/RecordView.swift:71-112` | `isSelectable = false` で本文コピー不可、`updateUIViewController` が空で切替未反映、非同期処理が `[self]` 強参照。JSON オブジェクト以外の本文も見られない。 | 選択＋ローカル限定期限付きコピー/共有を追加。キャンセル可能な `Task`（`[weak self]`）と `updateUIViewController` を実装し、配列 JSON / テキスト / Hex / `deflate` / `br` に対応。 |
| 6 | **`RecordsView` の非決定的な並び順** | `Interceptor/Views/RecordsView.swift:17-19` | SwiftData の対多リレーション配列を `.reversed()` しているだけで日時順が保証されない。 | `@Query` で `capturedAt` 降順ソート＋ページング（または明示的 `sorted(by:)`）へ変更。 |
| 7 | **`VPNSetting` の状態二重管理・遷移制御不足** | `Interceptor/Components/VPNSetting.swift:15-60` | `@State isConnected` と `Mudmouth` 状態が二重管理され、遷移中（`.connecting`/`.disconnecting`）の跳ね返り・連打競合・外部切断未反映が起きる。 | `NEVPNStatus` を Single Source of Truth として公開し、操作中フラグで連打を防止、失敗エラーを明示表示。 |
| 8 | **未実装ロック UI の残存＆翻訳キー逆転バグ** | `Interceptor/Components/TokenList.swift:41-111`<br>`Interceptor/Localizable.xcstrings:516-649` | `.disabled(true)` の鍵付き未実装項目が並び Guideline 2.1 リスク。`LABEL_REGENERATE_FROM_GAME_WEB_TOKEN` と `LABEL_OPEN_APP_WHEN_TOKEN_EXPIRED` の訳が逆転。 | 未実装セクションを本番ビルドから削除。翻訳キーと値を整合させ、`TokenList.swift:107,110` の `"ENABLED"`/`"DISABLED"` も `LocalizedStringKey` 化。 |
| 9 | **CI / Lint / Fastlane / プロジェクト設定の不備** | `.swiftlint.yml:1`<br>`.github/workflows/ios.yml:39-49`<br>`fastlane/Fastfile:26-47`<br>`Interceptor.xcodeproj/project.pbxproj` | `.swiftlint.yml` L1 が `xcluded:` とタイポ。CI に Lint/Format/400行/Commitlint なし。`$HOME/.netrc` 未削除。`Fastfile` で `scan` 無効＆署名矛盾。`Mudmouth` 二重登録、`-FIR*` 残骸、iOS 17 vs テスト 18.5 乖離。 | `.swiftlint.yml` 修正、規約準拠の `integration.yaml` / `deployment.yaml` 化（5 ゲート導入、`GIT_CONFIG_*` 認証）、`Fastfile` の `readonly` 真偽値バグ修正＆手動署名統一、不要参照・残骸の削除。 |

---

### B. 各エージェント独自の重要発見（クロスレビューによる補完）

#### Opus の独自発見（依存・脆弱性・`Mudmouth` コアエンジン精査）
- **[Critical] 依存パッケージ `qtmleap/swifty-logger` が 404 でクリーンビルド不能**（`Package.resolved:229-234`, `../Mudmouth/Package.swift:21`）
  - 修正案：`Mudmouth` の依存 URL を新リポジトリへ更新して新タグ発行 → `Package.resolved`・CI・README のリビジョン更新 → キャッシュなし環境で依存解決検証。
- **[High] 既知脆弱性を含む SwiftNIO 系固定版**（`Package.resolved:175-189`）
  - `swift-nio 2.86.0`（`GHSA-r3rc-9hpw-54v9`, `GHSA-rj37-6j9x-74q6`）、`swift-nio-ssl 2.33.0`（`CVE-2026-43820`）。
  - 修正案：`swift-nio >= 2.101.0`、`swift-nio-ssl >= 2.37.2` へ更新。
- **[High] `Mudmouth` の証明書・秘密鍵管理の重大欠陥**
  - リーフ証明書に CA 権限 (`isCertificateAuthority` / `keyCertSign`) が付与され、ルート CA に Name Constraints がない（`Mudmouth:Extensions/Certificate.swift:67-70,104-110`）。
  - CA 秘密鍵の DER 16進文字列を画面にそのまま表示（`Mudmouth:Views/CertificateView.swift:51-55`）。
  - Keychain 一時読み取り失敗を `try?` で潰し、既存 CA を上書き再生成する（`Mudmouth:Classes/Mudmouth.swift:246-271`）。
  - 修正案：リーフから CA 権限を除去、CA に `pathLen=0`＋Name Constraints を設定、秘密鍵表示を削除して公開鍵フィンガープリントのみ表示、`errSecItemNotFound` 時のみ再生成。
- **[High] `Mudmouth` の Tunnel 安定性・クラッシュ・審査リスク**
  - 本文無制限バッファ＋`mainContext` 保存による Extension メモリ圧迫（`Mudmouth:Models/Record.swift:141-192`, `ProxyHandler.swift:42-89`）→ 1〜2MB 上限＋`ModelActor`＋自動削除。
  - `head.host!` 強制アンラップでループバック経由の不正要求により Tunnel クラッシュ（`Mudmouth:Models/Record.swift:134`）→ 検証済み CONNECT ホストを使用し欠落時は 400。
  - 非公開 `App-prefs:` URL スキーム使用（`Mudmouth:Views/FirstLaunchView.swift:302,310`）→ `UIApplication.openSettingsURLString`＋手順図解へ置換。
  - 複数 `Set-Cookie` 破壊、失敗通信の未記録、SwiftData `fatalError`/`try!`、iOS 設定アプリからの VPN 起動不可（`invalidOptions`）、`SwiftyLogger.configure()` 未呼出、`ITSAppUsesNonExemptEncryption = NO` の妥当性要確認。

#### Astra の独自発見（Apple ポリシー・プライバシー・データガバナンス精査）
- **[Critical] Apple TN3120（Packet Tunnel Provider の非対応用途）＆ Guideline 5.2.2（第三者サービス許諾）**
  - `PacketTunnelProvider` 内でローカルプロキシをホストする構成は Apple TN3120 で明示的に非対応とされている。公開前に Apple DTS 等で適合性を確認し、必要に応じて製品構成（開発者管理アプリの診断や持ち込みログ解析等）を再検討する必要がある。
- **[High] 同意確認前の既存機密データ読み込み＆旧データ移行**（`Interceptor.swift:23`, `Tuberose.swift:56-59,132-140`）
  - 起動時の `Tuberose` 初期化で同意前に Keychain 読み込み・旧データ移行が走る。未同意時は読み込み・移行を行わず、同意撤回時はメモリ上の機密データも解放すべき。
- **[High] 機密情報の無保護表示＆審査資料の版ズレ・バックアップ除外裏付け不足**
  - トークン・ヘッダーの既定マスク、バックグラウンド時ブラー、必要に応じた生体認証（LocalAuthentication）の導入を推奨。
  - プロジェクトは Build 30 だが審査ノートは Build 31、また同意文で断言している「履歴のバックアップ除外」の裏付け（DB/WAL/SHM の `isExcludedFromBackup` 検証）と公開プライバシーポリシー本文との照合が必要。
- **[Medium/Low] テストの共有状態汚染＆Dynamic Type 対応**
  - Unit Test が本番 App Group 同意状態やポート 8888 を直接書き換えるため専用ストアへ分離すべき。`RecordsView` の 14pt 固定フォントを Dynamic Type 対応テキストスタイルへ変更。

#### Neon の独自発見（アプリ本体の細部バグ・Swift 実装精査）
- **[High] 起動直後の通知タップで `appDelegate.tuberose` が `nil` になるレース**（`Interceptor/Interceptor.swift:7,12-14,26-30`）
  - `.onAppear` での代入より先に通知デリゲートが発火するとトークン取得が黙殺される → `init()` で設定または `AppDelegate` が `Tuberose` を保持。
- **[High] 同意撤回時にローカル証明書サーバー `X509Proxy` (`127.0.0.1:8888`) が未停止**（`Interceptor/Classes/Tuberose.swift:66-72`）
  - `withdrawCaptureConsent()` で `try? X509Proxy.default.stop()` を呼び出すこと。
- **[High] `"ENABLED"` / `"DISABLED"` が日本語環境でも翻訳されないバグ**（`Interceptor/Components/TokenList.swift:107,110`）
  - 三項演算子の `String` 型が `Text(_: StringProtocol)` に解決されるため、`LocalizedStringKey` でラップが必要。
- **[Medium] 細部の実装・設定バグ**
  - `ContentView.swift:76` の `.introspect(.tabView, on: .iOS(.v18))` が単一バージョン指定で iOS 26.x で無効化（かつ非推奨 `NavigationView` 使用）。
  - `AccessToken.id` が `gtoken.payload.aud` で衝突リスクあり → `var id: String { host }` へ。
  - `HomeView.swift:56-62` の `Task(priority: .background)` 優先度逆転、`RecordView.swift:24` の `ForEach(..., id: \.self)` 重複衝突。
  - `fastlane/Fastfile:47` の `readonly: ENV["MATCH_FETCH_READ_ONLY_MODE"]` が Ruby で文字列 `"false"` でも truthy になるバグ → `== "true"` 比較へ。
  - 未使用の `TreeSitterJavaScript*` リンク削除、Keychain 保護レベルを `.whenUnlockedThisDeviceOnly` へ引き上げ、コピー時は `UIPasteboard` の `.localOnly`＋有効期限指定。

---

## 第3部：優先度付き統合改善ロードマップ

| フェーズ | 優先課題 | 対象リポジトリ | 完了条件（Definition of Done） |
|---|---|---|---|
| **P0：即時対応（ビルド復旧＆致命的リスク遮断）** | 1. `qtmleap/swifty-logger` 404 解消＋`swift-nio` (`>=2.101.0`) / `swift-nio-ssl` (`>=2.37.2`) 更新<br>2. Apple TN3120 / Guideline 5.2.2 に対する公開方針・適合性判断（一般公開は結論が出るまで保留）<br>3. `Mudmouth` 証明書修正（リーフから CA 権限除去・CA Name Constraints・秘密鍵画面表示削除・`errSecItemNotFound` 判定） | `Mudmouth` / `Interceptor` / 企画判断 | キャッシュなし環境でクリーンビルド＆テスト成功。既知 CVE 解消。リーフに CA 権限なし、秘密鍵が UI に露出しない。 |
| **P1：リリース必須（プライバシー・データ管理・安定性）** | 1. 対象ホスト定義の単一ソース化（5 vs 9 不一致解消＋`accounts.nintendo.com` 除外）<br>2. 全データ削除機能（履歴・Keychain トークン・旧同期データ・CA 鍵）と**未同意画面からの削除導線**＋同意前データ読込廃止＋撤回時 `X509Proxy.stop()`<br>3. `PacketTunnelProvider` の 0.25 秒ポーリング廃止（イベント駆動化）＋`Mudmouth` 本文サイズ上限・`head.host!` 強制アンラップ除去・`ModelActor` 化<br>4. `AppDelegate.tuberose` 起動レース修正、`App-prefs:` 削除、未実装ロック UI 除去 | `Interceptor` / `Mudmouth` | ホスト一致の自動テスト通過。再同意なしで全データ削除・再起動後 0 件確認。合成大容量データで Tunnel がクラッシュせずメモリ上限内に収まる。 |
| **P2：実用性・UX の大幅底上げ（競合差の縮小）** | 1. `CodeView` 修正（選択・ローカル限定期限付きコピー/共有・`updateUIViewController`・`[weak self]`）＋非 JSON/配列 JSON/`br`/`deflate` 表示<br>2. `Tuberose.refreshTokensFromRecords()` の差分・バックグラウンド化＆`expiresIn` を `capturedAt` 基準に修正<br>3. `RecordsView` の `capturedAt` 降順 `@Query` 化・検索/フィルタ・時刻/ステータス/エラー通信表示・cURL/HAR エクスポート<br>4. `VPNSetting` の単一状態ソース化（`NEVPNStatus`）、トークン画面の既定マスク＆バックグラウンド保護、`TokenList` 翻訳修正、`NavigationStack` 移行 | `Interceptor` / `Mudmouth` | 通信本文・トークンを安全にコピー/共有可能。履歴 1,000 件でも前面復帰時に UI が固まらない。日英・Dynamic Type で表示崩れ・未翻訳なし。 |
| **P3：開発基盤・CI/CD・テストの健全化** | 1. `.swiftlint.yml` タイポ修正＋規約準拠の `integration.yaml` / `deployment.yaml`（Lint / Format / 400行 / Test / Commitlint、`$HOME/.netrc` 廃止）<br>2. `Fastfile` 修正（`readonly` 真偽値バグ修正、`scan` 有効化、手動署名統一、`report.xml` 除外）<br>3. `project.pbxproj` 整理（`Mudmouth` 二重登録・未使用 `TreeSitterJavaScript*`・`-FIR*` 残骸削除、Deployment Target / Strict Concurrency 統一）<br>4. テスト拡充（`Mudmouth` `EmbeddedChannel` 統合テスト、専用 UserDefaults 分離、UI テスト分割、ビルド番号と審査資料の同期） | `Interceptor` / `Mudmouth` | 全 5 つの CI ゲートが PR で緑。`develop` と `master` の差分整理済み。審査ノート・Build 番号・プライバシーポリシーが単一リリース単位で一致。 |
