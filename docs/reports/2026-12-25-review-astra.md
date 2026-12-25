# Interceptor 独立レビュー

**総合評価：5.0 / 10**

Nintendo関連の通信を端末内で確認するという用途には明確な独自性があります。日英の同意画面、設定からの同意撤回、実機でのVPN停止確認、SwiftDataによる履歴表示など、個人開発のデバッグツールとして評価できる部分も多くあります。

一方、**現状のままApp Storeへの一般公開を推奨することはできません。** 特にAppleが明示しているPacket Tunnelの利用制約、第三者サービスに対する利用許諾、同意撤回後のデータ管理について、公開前に解決すべき課題があります。

## 調査範囲と前提

- 対象コミットは `371c677`
- Swiftファイル全18本、計2,119行
- アプリ・拡張のInfo.plist、Entitlements、Privacy Manifest
- 日英83項目のString Catalog、Xcodeプロジェクト、共有Scheme、SwiftPM依存関係
- XCTest、XCUITest、GitHub Actions、Fastlane、開発設定、審査資料
- 競合6製品の公開情報およびApple公式技術文書

ファイルは変更していません。plist類とXcodeプロジェクトの構文検証は成功しました。ビルドや実機テストは実行していないため、以下は静的レビューです。

また、通信処理・証明書管理を担当する外部パッケージMudmouthの内部実装は、このリポジトリの評価範囲に含めていません。第三者サービスの認証情報取得・利用を強化する方法や脆弱性探索も対象外とし、プライバシー保護、製品品質、保守性を中心に評価しています。

---

# 第1部　機能評価・競合比較

## 1. 採点結果

| 評価項目 | スコア | 評価 |
|---|---:|---|
| コア機能 | **3.5 / 10** | 基本的な履歴閲覧が中心 |
| 独自性・特化用途 | **7.5 / 10** | 対象と利用目的が明確 |
| UX・UI・導入ハードル | **5.5 / 10** | 同意画面は良好、通常画面に改善余地 |
| セキュリティ・プライバシー・審査適合性 | **3.0 / 10** | Appleの技術制約とデータ管理が重大な課題 |
| 安定性・パフォーマンス | **4.5 / 10** | 大量履歴やライフサイクルの検証不足 |
| 開発基盤・保守性 | **6.0 / 10** | テスト基盤はあるがCIと依存管理が不十分 |
| **総合** | **5.0 / 10** | **特化型ツールとして有望だが公開前の課題が大きい** |

総合点は6項目の単純平均です。Appleの審査上の課題は、総合点とは別にリリース判断の条件として扱います。

## 2. 競合との比較

競合についてはiOS版の公開情報を参照しています。デスクトップ版固有の機能は評価から除外しました。

| 製品 | 製品としての強み | Interceptorとの差 |
|---|---|---|
| [Proxyman](https://apps.apple.com/us/app/proxyman-capture-https/id1551292695) | 多条件検索、JSONツリー、Mac連携、生体認証による保護 | 閲覧効率と機密情報の保護機能に大きな差 |
| [Charles Proxy](https://apps.apple.com/us/app/charles-proxy/id1134218562) | 通信内容の確認、デスクトップへのセッション移行 | デバッグ作業の継続性に優れる |
| [Stream](https://apps.apple.com/us/app/stream-network-debug-tool/id1312141691) | JSON・フォーム・ファイル表示、HAR対応 | データ形式と相互運用性が豊富 |
| [HTTP Catcher](https://apps.apple.com/za/app/http-catcher/id1445874902) | WebSocket表示、履歴検索、HEXビューア | 解析対象と検索性に優れる |
| [Surge](https://apps.apple.com/us/app/surge-6/id1442620678) | ネットワーク計測、統計、リモートダッシュボード | ネットワーク全体を管理する多機能製品 |
| [Reqable](https://apps.apple.com/us/app/reqable/id6473166828) | APIテスト、gRPC、WebSocket、複数端末での作業 | 開発者の検証作業全体を支援 |
| **Interceptor** | 特定サービス向けの履歴整理、日英対応、端末内での閲覧 | 用途が限定され、必要な画面が比較的少ない |

### Interceptorの実装状況

| 機能 | 状況 | 根拠 |
|---|---|---|
| ホスト別履歴 | ○ | [HomeView.swift:17](./Interceptor/Views/HomeView.swift:17) |
| メソッド・ステータス表示 | ○ | [RecordsView.swift:24](./Interceptor/Views/RecordsView.swift:24) |
| リクエスト・レスポンス切り替え | ○ | [RecordView.swift:119](./Interceptor/Views/RecordView.swift:119) |
| JSON構文ハイライト | ○ | [CodeView.swift:44](./Interceptor/Views/CodeView.swift:44) |
| 一部テキスト選択 | △ | [RecordView.swift:29](./Interceptor/Views/RecordView.swift:29) |
| JSON本文のテキスト選択 | × | [CodeView.swift:48](./Interceptor/Views/CodeView.swift:48) |
| 履歴検索・絞り込み | × | [RecordsView.swift:17](./Interceptor/Views/RecordsView.swift:17) |
| 履歴の個別削除 | × | [HomeView.swift:48](./Interceptor/Views/HomeView.swift:48) |
| HAR・セッション共有 | 未確認 | アプリ内に該当UIなし |
| WebSocket・gRPC専用表示 | 未確認 | アプリ内に該当UIなし |
| 同意撤回 | ○ | [DataUseConsentView.swift:35](./Interceptor/Views/DataUseConsentView.swift:35) |
| アプリ内での認証情報削除 | × | [TokenList.swift:50](./Interceptor/Components/TokenList.swift:50) |

### ① コア機能　3.5 / 10

**良い点**

- ホストごとに整理されたシンプルな階層構造。
- HTTPメソッドの色分け。
- Header、Query、Cookie、JSONの区分。
- RunestoneとTree-sitterによる構文表示。
- リクエストとレスポンスを切り替えて確認できる。

**悪い点**

- 履歴が増えたときに検索・絞り込みができない。
- 一覧に通信日時や所要時間、サイズが表示されない。
- JSON以外の本文を確認するUIが限定的。
- 汎用的なデバッグ製品との相互運用性が低い。
- HTTP/2やHTTP/3の実際の対応状況は、このリポジトリだけでは判定できない。

汎用デバッグツールとしてProxymanやReqableと比較すると機能差は大きいです。

### ② 独自性・特化用途　7.5 / 10

**良い点**

- 特定サービス利用者に対象を絞った製品設計。
- サービス単位で情報を整理する専用画面。
- 日本語環境を重視した設計。
- 一般的なネットワークデバッグツールより画面構成が単純。

**悪い点**

- 第三者サービスの仕様・提供状況・利用条件に強く依存する。
- 対象サービスの利用者以外には価値が限定される。
- サービス側の変更により製品価値が大きく変化し得る。
- 現在の差別化要素にはApp Storeでの継続的な提供可能性という課題がある。

独自性自体は高く評価できます。長期的には、利用許諾が明確なサービスや開発者自身のアプリを対象にした診断機能へ価値を移すことを推奨します。

### ③ UX・UI　5.5 / 10

**良い点**

- 同意画面を5つの説明カードに整理。
- アクセシビリティサイズ時のレイアウト切り替え。
- 同意とVPN設定、証明書設定、通知許可を分離。
- 同意撤回に確認ダイアログがある。
- iPadのナビゲーション表示を考慮している。

**悪い点**

- 初回起動時に同意画面からプライバシーポリシーを直接開けない。
- 同意撤回後、データを消去するためにも再同意が必要。
- 空の履歴画面に案内がない。
- 使用できない設定項目が多数存在する。
- 設定ボタンを押した後の結果が分かりにくい箇所がある。
- 通常の履歴一覧はDynamic Type対応が弱い。

### ④ セキュリティ・プライバシー・審査適合性　3.0 / 10

**良い点**

- 新規トークン保存でKeychain同期を無効化。
- `afterFirstUnlockThisDeviceOnly` の採用。
- 同意バージョンの管理。
- アプリと拡張の双方にPrivacy Manifestが存在する。
- リポジトリ内の本番Swiftコードには、取得した認証情報を直接ログ出力する実装は確認されなかった。
- Firebase関連のパッケージは現在の依存一覧に存在しない。

**悪い点**

- Packet Tunnelの利用方法がAppleの明示する非対応用途に該当する。
- 認証情報と通信履歴が別々に保存され、削除手段も統一されていない。
- 同意前の既存データ読み込みがある。
- 機密情報を保護するアプリ内ロックや表示時のマスキングがない。
- 第三者サービスに関する利用許諾の根拠をリポジトリ内で確認できない。

Appleの[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)では、5.1.1のデータ利用、5.2.2の第三者サービス、5.4のVPNアプリ、5.5のMDM・構成プロファイルが特に重要です。各条項の適用範囲について最終判断を下すのはAppleです。

### ⑤ 安定性・パフォーマンス　4.5 / 10

**良い点**

- `@MainActor` によるアプリ状態管理。
- JSON表示用の状態生成をバックグラウンドへ移している。
- VPN停止・再起動・同意撤回について過去の実機検証記録がある。
- 不正な入力の一部に回帰テストが存在する。

**悪い点**

- フォアグラウンド復帰時の大量履歴処理。
- 履歴の保持件数や保存容量に対する明確な制限を確認できない。
- 非同期処理と画面表示の寿命管理が弱い。
- PacketTunnelの実測メモリ使用量、長時間動作、メモリ圧迫時の検証記録が不足している。

PacketTunnelのメモリ上限を一律に15 MBや50 MBと断定する根拠はありません。対象OS・端末・実際の拡張プロセスでの計測が必要です。

### ⑥ 開発基盤・保守性　6.0 / 10

**良い点**

- 単体テスト11メソッド、UIテスト9メソッド。
- 同意フローの回帰テスト。
- 日英83項目の翻訳。
- CIで専用Simulatorを作成。
- SwiftPMの解決結果と主要依存リビジョンを管理。
- Fastlaneによる署名・TestFlight向け処理。
- 過去の検証結果と未検証項目をドキュメントに記録。

**悪い点**

- 単一クラスへの責務集中。
- ローカルの兄弟リポジトリと非公開依存への依存。
- 現行のプロジェクト共通CI規約を満たしていない。
- 設定ファイルの誤記。
- テストの一部が実データや共有状態に依存。
- 最低サポートOSとテスト対象OSの乖離。

---

# 第2部　コードレビュー

重大度は、公開可否、利用者への影響、データ管理、再現性を基準に判定しました。

| 重大度 | 件数 |
|---|---:|
| Critical | 1 |
| High | 7 |
| Medium | 10 |
| Low | 5 |
| 合計 | **23** |

## Critical

### C-01　Packet Tunnelの利用形態がAppleの非対応用途に該当する

**対象**

- [PacketTunnelProvider.swift:19–33](./PacketTunnel/PacketTunnelProvider.swift:19)
- [PacketTunnelProvider.swift:44–64](./PacketTunnel/PacketTunnelProvider.swift:44)
- [review-notes-build31.txt:7](./docs/app-review/review-notes-build31.txt:7)

**問題**

現行設計はPacket Tunnel内でローカルプロキシを稼働させる形態です。

Appleの[TN3120 — Expected use cases for Network Extension packet tunnel providers](https://developer.apple.com/documentation/technotes/tn3120-expected-use-cases-for-network-extension-packet-tunnel-providers)では、Packet Tunnel Provider内でネットワークリスナーやプロキシサーバーをホストする利用方法を明示的に非対応としています。

これは製品の根幹に関わります。既存の競合製品がApp Storeで提供されていても、現行設計についてAppleのサポートや審査承認を保証する根拠にはなりません。

**修正案**

- 公開前にApple Developer Technical Supportへ用途と構成を提示し、適合性を確認する。
- 対応可能な製品範囲が確認できるまで一般公開を保留する。
- 必要に応じ、開発者が管理するアプリ内の診断や、利用者が持ち込んだ匿名化済み記録の閲覧を中心に製品構成を再検討する。

---

## High

### H-01　同意撤回後に保存データを削除できない

**対象**

- [ContentView.swift:22–44](./Interceptor/ContentView.swift:22)
- [Tuberose.swift:70–76](./Interceptor/Classes/Tuberose.swift:70)
- [HomeView.swift:48–68](./Interceptor/Views/HomeView.swift:48)
- [Localizable.xcstrings:1216](./Interceptor/Localizable.xcstrings:1216)

**問題**

同意撤回するとHomeとSettingsの両方が利用できなくなります。保存済みの履歴は残る一方、削除操作はHomeにしかありません。

利用者が同意撤回後にすべてのデータを消したい場合、再度同意する必要があります。

**修正案**

未同意画面から以下を利用可能にしてください。

- 保存履歴の削除
- 保存済み認証情報の削除
- 証明書・VPN構成の削除方法
- プライバシーポリシー
- 問い合わせ先

データ削除に通信取得への再同意を必要としない設計が望まれます。

### H-02　同意の確認前に既存の認証情報を読み込んでいる

**対象**

- [Interceptor.swift:23](./Interceptor/Interceptor.swift:23)
- [Tuberose.swift:56–59](./Interceptor/Classes/Tuberose.swift:56)
- [Tuberose.swift:132–140](./Interceptor/Classes/Tuberose.swift:132)

**問題**

アプリ起動時に共有クライアントが生成され、その初期化処理から保存済みの認証情報を読み込みます。旧バージョンのデータをローカルへコピーする処理もあります。

同意画面によってUIを隠していても、内部では既存の機密データにアクセスしています。

**修正案**

未同意時は機密データの読み込み・移行を行わず、撤回時はメモリ上の機密データを解放してください。旧データの処理には明示的な削除・移行方針を設けます。

### H-03　保存済み認証情報の削除・保持期限管理が不足

**対象**

- [Tuberose.swift:42–48](./Interceptor/Classes/Tuberose.swift:42)
- [TokenList.swift:106–158](./Interceptor/Components/TokenList.swift:106)
- [HomeView.swift:57–62](./Interceptor/Views/HomeView.swift:57)

**問題**

履歴の全削除とKeychainの保存項目が分離されています。アプリ内には保存済み認証情報を削除するUIが見当たりません。

旧同期データも別に残る可能性が資料で説明されています。

**修正案**

保存する情報を必要最小限に減らし、不要な認証情報は永続化しない方針を優先してください。保存が必要と判断した項目についても、保持期限、個別削除、全削除、旧データの扱いを明文化します。

### H-04　機密情報が初期状態からそのまま表示される

**対象**

- [TokenList.swift:106–151](./Interceptor/Components/TokenList.swift:106)
- [RecordView.swift:14–35](./Interceptor/Views/RecordView.swift:14)

**問題**

認証情報やアカウント関連情報が画面上で直接表示されます。通信詳細の各セクションも初期状態で展開されています。

**修正案**

- 機密値を既定でマスクする。
- 機密情報の表示自体を必要最小限にする。
- バックグラウンド移行時に保護画面へ切り替える。
- 必要に応じてLocalAuthenticationによる再認証を設ける。

### H-05　画面上の対象ホストと拡張の設定が一致していない

**対象**

- [Tuberose.swift:23–39](./Interceptor/Classes/Tuberose.swift:23)
- [ServerListView.swift:15–20](./Interceptor/Views/ServerListView.swift:15)
- [PacketTunnelProvider.swift:52–58](./PacketTunnel/PacketTunnelProvider.swift:52)
- [審査チェックリスト:15](./docs/app-review/README.md:15)

**問題**

設定画面の一覧は9件、拡張のプロキシ対象設定は5件です。ユーザーに表示される対象範囲と実装上の指定が一致していません。

実際の通信処理範囲は外部パッケージの挙動にも依存するため、表示件数だけから断定できません。

**修正案**

対象を必要最小限に縮小したうえで、説明画面・設定画面・審査資料に共通の対象範囲を使用してください。説明と実際の設定が一致することを自動テストします。

### H-06　履歴削除の失敗が利用者に通知されない

**対象**

- [HomeView.swift:55–66](./Interceptor/Views/HomeView.swift:55)
- [InterceptorUITests.swift:412–420](./InterceptorUITests/InterceptorUITests.swift:412)

**問題**

履歴削除で発生したエラーを `try?` で破棄しています。削除後の保存結果も明示的に検証されていません。

UIテストは削除ボタン操作後にHome画面が表示されることを確認しているだけです。実際に保存済みデータが消えたことは保証していません。

関連レコードの削除規則もMudmouth内に存在するため、現状のリポジトリから完全削除を保証できません。

**修正案**

削除の成功・失敗を明示し、永続化後に残件数を検証してください。合成データを投入したテストで、再起動後にも関連レコードが残っていないことを確認します。

### H-07　審査資料と現行実装の整合性が未確定

**対象**

- [審査資料README:73–86](./docs/app-review/README.md:73)
- [review-notes-build31.txt:3–22](./docs/app-review/review-notes-build31.txt:3)
- [privacy-policy-draft.md:3–9](./docs/app-review/privacy-policy-draft.md:3)
- [project.pbxproj:615](./Interceptor.xcodeproj/project.pbxproj:615)
- [project.pbxproj:755](./Interceptor.xcodeproj/project.pbxproj:755)

**問題**

プロジェクト上のビルド番号は30ですが、Build 31向け審査資料が存在します。現在の必須同意画面について、旧ビルドの実機検証結果はそのまま適用できません。

公開ポリシーとの照合も資料上では未完了です。今回の調査でも公開ページ本文を独立に確認できませんでした。

**修正案**

対象リリースのコミット、アーカイブ、実機検証結果、公開ポリシー、ストア説明文、審査ノートを一つのリリース単位で照合してください。

第三者サービスの利用許諾についても、[Appleの5.2.2](https://developer.apple.com/app-store/review/guidelines/#intellectual-property)に対応できる根拠を確認する必要があります。

---

## Medium

### M-01　フォアグラウンド復帰時にMainActorで過剰な処理を行う

**対象**

- [Tuberose.swift:15](./Interceptor/Classes/Tuberose.swift:15)
- [Tuberose.swift:89–105](./Interceptor/Classes/Tuberose.swift:89)
- [Tuberose.swift:143–151](./Interceptor/Classes/Tuberose.swift:143)

**問題**

前面復帰時に、メインコンテキストによる履歴の取得・解析・Keychain操作が実行されます。履歴量が増えると画面復帰時の応答性が低下する可能性があります。

**修正案**

不必要な履歴の再処理と機密データの再読み込みを廃止し、保存量を抑制してください。合成履歴を使って起動時間と前面復帰時間を計測します。

### M-02　履歴一覧が大量データを想定していない

**対象**

- [HomeView.swift:17–35](./Interceptor/Views/HomeView.swift:17)
- [RecordsView.swift:17–44](./Interceptor/Views/RecordsView.swift:17)

**問題**

関連配列へのアクセスで件数を求め、履歴一覧では配列を逆順に表示しています。データ量に比例して取得・表示負荷が増える可能性があります。

また、配列を逆順にするだけでは日時順であることを保証できません。

**修正案**

閲覧用データの保持上限と自動削除方針を設け、匿名化済み記録の一覧では明示的に日時順を指定してください。大量の合成データでメモリと描画時間を測定します。

### M-03　同意撤回処理の終了確認が不十分

**対象**

- [Tuberose.swift:66–76](./Interceptor/Classes/Tuberose.swift:66)
- [PacketTunnelProvider.swift:23–39](./PacketTunnel/PacketTunnelProvider.swift:23)
- [ContentView.swift:31–48](./Interceptor/ContentView.swift:31)

**問題**

同意撤回時、アプリは停止要求を送信して直ちに同意画面へ戻ります。停止完了を利用者に示す仕組みがありません。

拡張側にも定期的な同意チェックがありますが、実際の停止完了時刻や失敗時の挙動に関する保証は確認できません。

**修正案**

「停止要求中」「停止確認済み」「停止結果を確認できない」を区別してください。撤回時に停止を確認できなかった場合は、OS設定からの停止方法を案内します。

### M-04　PacketTunnelの定期監視と非同期終了処理の検証不足

**対象**

- [PacketTunnelProvider.swift:13–39](./PacketTunnel/PacketTunnelProvider.swift:13)
- [InterceptorTests.swift:170–185](./InterceptorTests/InterceptorTests.swift:170)

**問題**

0.25秒間隔のTimerが存在し、通常停止と同意撤回による停止が別経路になっています。長時間動作時の消費電力や、終了処理が重なった場合の検証がありません。

既存テストで停止を2回呼んでいますが、並行停止や拡張ライフサイクル全体の検証にはなっていません。

**修正案**

現行構成の適合性を解決したうえで、停止処理の重複や残存タスクがないことを合成環境で検証してください。終了後に監視処理が残らないことも確認します。

### M-05　`@unchecked Sendable` の必要性が説明されていない

**対象**

- [AccessToken.swift:12–22](./Interceptor/Structs/AccessToken.swift:12)
- [project.pbxproj:602](./Interceptor.xcodeproj/project.pbxproj:602)
- [project.pbxproj:743–744](./Interceptor.xcodeproj/project.pbxproj:743)

**問題**

`AccessToken` は `@unchecked Sendable` を宣言しています。外部型を含むため、実際のSendable適合性はこのリポジトリだけでは保証できません。

アプリのSwift言語モードは5で、拡張には完全なConcurrencyチェックが明示されていますが、アプリ本体には同等の指定がありません。

**修正案**

機密データを扱う型は必要以上にActor境界を越えない設計にし、可能な型から通常の `Sendable` 適合へ移行します。アプリ側でもStrict Concurrencyの警告を段階的に解消してください。

### M-06　CodeViewの更新処理とキャンセル管理が不足

**対象**

- [CodeView.swift:21–35](./Interceptor/Views/CodeView.swift:21)
- [CodeView.swift:44–63](./Interceptor/Views/CodeView.swift:44)

**問題**

`updateUIViewController` が空です。同じControllerが再利用され、入力テキストが変わった場合に表示が更新されません。

また、非同期処理がControllerを強参照しているため、大きなJSONを開いて直ちに戻った場合でも処理が継続する可能性があります。

**修正案**

表示対象の変更を検出し、古い描画処理をキャンセルできる構造へ変更してください。大きな本文は既定で全文を展開せず、表示上限を設けます。

### M-07　VPN設定画面のローカル状態が重複している

**対象**

- [VPNSetting.swift:15–31](./Interceptor/Components/VPNSetting.swift:15)
- [VPNSetting.swift:44–60](./Interceptor/Components/VPNSetting.swift:44)
- [Tuberose.swift:52–54](./Interceptor/Classes/Tuberose.swift:52)

**問題**

画面内の `@State isConnected` と、クライアントから取得する接続状態が併存しています。操作中の状態を表す値もないため、処理要求と画面表示の関係が曖昧です。

**修正案**

表示上の接続状態、操作中、停止確認待ちを区別します。状態表示の同期だけで新たなネットワーク操作が発生しないことを、モックを用いたUIテストで確認してください。

### M-08　テストが共有状態と実際のアカウント環境に依存している

**対象**

- [InterceptorTests.swift:138–185](./InterceptorTests/InterceptorTests.swift:138)
- [InterceptorUITests.swift:213–258](./InterceptorUITests/InterceptorUITests.swift:213)
- [InterceptorUITests.swift:450–455](./InterceptorUITests/InterceptorUITests.swift:450)

**問題**

一部の単体テストがApp Groupの実際の同意状態を変更します。また実機テストには第三者アプリの画面操作やスクリーンショット保存が含まれます。

終了時に復元する処理があっても、テストプロセスの異常終了時には復元されない可能性があります。

**修正案**

- テスト専用のUserDefaultsと保存領域を利用する。
- 実アカウントに依存するテストを合成データへ置換する。
- 機密情報を含む可能性のある画面の自動添付をやめる。
- テスト実行前後の状態を独立に検証する。

### M-09　GitHub Actionsが共通開発規約を満たしていない

**対象**

- [ios.yml:1–21](./.github/workflows/ios.yml:1)
- [ios.yml:71–116](./.github/workflows/ios.yml:71)
- [InterceptorUITests.swift:464](./InterceptorUITests/InterceptorUITests.swift:464)

**問題**

現在のワークフローは `ios.yml` のみで、自動テスト以外の共通品質ゲートが不足しています。

| 共通規約 | 現状 |
|---|---|
| Linter | 未実装 |
| Formatter check | 未実装 |
| 400行上限 | 未実装 |
| 自動テスト | 実装済み |
| Commitlint | 未実装 |
| integration.yaml | なし |
| deployment.yaml | なし |

UIテストファイルも既に464行です。

**修正案**

共通テンプレートに基づいて品質確認を整備し、UIテストを同意、設定、ナビゲーション、テスト共通処理に分割してください。公開処理は審査上の課題が解決するまで無効のまま管理することを推奨します。

### M-10　CIの認証情報管理とFastlaneのリリース前確認が不足している

**対象**

- [ios.yml:40–49](./.github/workflows/ios.yml:40)
- [ios.yml:78–85](./.github/workflows/ios.yml:78)
- [Fastfile:24–36](./fastlane/Fastfile:24)
- [過去のCI設定記録:242–244](./docs/superpowers/plans/2026-10-04-review-fixes.md:242)

**問題**

CIはホームディレクトリの `.netrc` を書き換えており、明示的な復元処理がありません。過去の設定記録では、専用の読み取り限定認証情報への移行も課題として残っています。現在のSecretの実際の権限は確認していません。

Fastlaneでは `scan` がコメントアウトされ、アップロード前の検証がレーン内で強制されていません。

**修正案**

専用の短命・最小権限認証を利用し、ジョブ終了時の後処理を保証してください。配布前に同一コミットの品質確認、署名、Privacy Manifest、リリース資料の照合を必須とします。

---

## Low

### L-01　SwiftLint設定のスペルミス

**対象**

[.swiftlint.yml:1](./.swiftlint.yml:1)

`excluded` が `xcluded` になっています。除外設定が意図どおり適用されない可能性があります。

**修正案**

正しいキーへ変更し、設定ファイルの警告をCIで検出してください。

### L-02　Mudmouthの依存参照が重複している

**対象**

- [project.pbxproj:133–134](./Interceptor.xcodeproj/project.pbxproj:133)
- [project.pbxproj:224–225](./Interceptor.xcodeproj/project.pbxproj:224)
- [project.pbxproj:866–873](./Interceptor.xcodeproj/project.pbxproj:866)

アプリターゲットに同じ製品名を持つ依存参照が二重に存在します。実際の二重リンク障害は確認していません。

**修正案**

依存参照を整理し、不要な参照を削除してください。

### L-03　使用できない設定と翻訳キーの不一致

**対象**

- [TokenList.swift:52–105](./Interceptor/Components/TokenList.swift:52)
- [ServerListView.swift:21–28](./Interceptor/Views/ServerListView.swift:21)
- [Localizable.xcstrings:516](./Interceptor/Localizable.xcstrings:516)
- [Localizable.xcstrings:644](./Interceptor/Localizable.xcstrings:644)

利用できないトグル、入力欄、追加ボタンが表示されています。また、アプリを開く操作と再生成操作の翻訳キーが逆転しています。

**修正案**

未提供機能のUIを削除し、表示文字列とキーの意味を一致させてください。

### L-04　Firebase削除後のデバッグ設定が残っている

**対象**

- [Interceptor.xcscheme:79–88](./Interceptor.xcodeproj/xcshareddata/xcschemes/Interceptor.xcscheme:79)
- [InterceptorUITests.swift:347–352](./InterceptorUITests/InterceptorUITests.swift:347)

Firebaseのデバッグ起動引数と旧トラッキング許可ダイアログ用の処理が残っています。

現行の依存関係からFirebase SDKの利用を示す証拠はありませんが、審査説明や保守作業を分かりにくくしています。

**修正案**

不要な起動引数と旧UIテスト処理を削除してください。

### L-05　最低対応OS・アクセシビリティ・テスト環境の乖離

**対象**

- [project.pbxproj:591](./Interceptor.xcodeproj/project.pbxproj:591)
- [project.pbxproj:653](./Interceptor.xcodeproj/project.pbxproj:653)
- [RecordsView.swift:28–40](./Interceptor/Views/RecordsView.swift:28)
- [ios.yml:55–65](./.github/workflows/ios.yml:55)

アプリはiOS 17対応ですが、テストは18.5以上を要求し、CIは利用可能な最新ランタイムを選択します。

また、履歴一覧では14ptの固定フォントが使用されています。

**修正案**

最低対応OSの検証を追加し、固定フォントをDynamic Type対応のテキストスタイルへ変更してください。日本語、VoiceOver、iPad Split Viewの確認も必要です。

---

# 補足　Privacy Manifestと証明書管理

以下のファイルは構文上正常で、アプリと拡張のApp Group識別子も一致しています。

- [Interceptor.entitlements:5–12](./Interceptor/Interceptor.entitlements:5)
- [PacketTunnel.entitlements:5–12](./PacketTunnel/PacketTunnel.entitlements:5)
- [Interceptor/PrivacyInfo.xcprivacy:5–22](./Interceptor/PrivacyInfo.xcprivacy:5)
- [PacketTunnel/PrivacyInfo.xcprivacy:5–22](./PacketTunnel/PrivacyInfo.xcprivacy:5)

両方のManifestでUserDefaultsに関する理由コード `CA92.1` と `1C8F.1` が宣言されています。

Appleの[App Privacy Details](https://developer.apple.com/app-store/app-privacy-details/)では、端末内だけで処理されるデータは原則として収集に該当しません。ただし、これだけでアプリ全体の「Data Not Collected」申告が適切だと保証することはできません。

特に以下は外部依存と最終アーカイブを含む確認が必要です。

- 証明書と秘密鍵の実際の保存属性。
- 旧バージョンからの同期済みデータの取り扱い。
- 共有履歴ストアのバックアップ除外設定。
- 拡張および依存ライブラリのログ出力。
- 依存SDKを含めた最終的なPrivacy Report。
- 証明書削除後および同意撤回後の状態。

[Localizable.xcstrings:1184–1196](./Interceptor/Localizable.xcstrings:1184)では履歴がバックアップ対象から除外される旨を明言しています。この保証について、リポジトリ内のソースだけでは独立した裏付けを得られませんでした。

---

# 最優先で着手すべき改善アクション Top 5

| 順位 | アクション | 関連指摘 | 完了条件 |
|---:|---|---|---|
| **1** | Apple公式のNetwork Extension利用制約と第三者サービス利用許諾を解決する | C-01、H-07 | 対応可能な製品範囲と許諾根拠が明確 |
| **2** | 同意撤回後のデータ削除と保持期限を整備する | H-01〜03、H-06 | 再同意なしで保存データを削除できる |
| **3** | 機密情報の保存・表示を最小化する | H-04、H-05 | 不要な情報を保持せず、表示は既定で保護される |
| **4** | 大量履歴・同意撤回・終了処理の品質を検証する | M-01〜07 | 合成データで性能、停止完了、削除結果を検証できる |
| **5** | CI・テスト・審査資料を共通規約に合わせる | H-07、M-08〜10、L-01〜05 | 品質ゲートが揃い、対象ビルドと検証記録が一致する |

## 最終所見

Interceptorの最大の強みは**用途を理解しやすい専用UIと、端末内で情報を整理する製品コンセプト**です。同意画面の改善や過去の実機試験など、品質向上への取り組みも確認できました。

最も優先すべきなのは、Appleがサポートする技術範囲と、利用者が自身のデータを管理できる仕組みの確立です。ここが未解決のまま機能を増やすと、後から製品全体の設計変更が必要になる可能性があります。

**現時点の判定は、開発継続には価値あり、一般公開は保留を推奨です。**
