# Interceptor 1.1.0 TestFlight review notes

These notes describe the plugin and hook behaviour that ships in the 1.1.0 build. No App Store 1.1.0 submission or Apple approval is claimed.

## English build notes

Interceptor 1.1.0 (TestFlight beta) - What to Test

Plugins (Settings > Plugins)
Plugins are JavaScript files from a repository or an imported file. You can browse them, read their source, run them against synthetic data, and approve them to run on live captured traffic. Installing or importing runs nothing on your traffic.

What an approved plugin can do
- Runs inside the app's packet tunnel, only on captured HTTPS traffic that matches its declared hosts, methods, paths and status codes, and only while capture consent is in effect.
- Reads only the metadata, headers, query keys and JSON bodies listed on its approval screen.
- Can change JSON request or response bodies when the approval screen says so.
- Can send data, including sign-in information it is allowed to read, to external hosts. Every destination must be declared in the plugin's `outbound` list and is shown with a warning before approval.
  - `Interceptor.send` sends a GET to the exact declared URL with declared headers only.
  - `fetch` (response.onLeave only) reaches only a declared scheme, host, port and method (GET, POST or PUT); the path, headers and JSON body are chosen by the script. Anything else is rejected and nothing is sent.
- Outbound traffic uses HTTPS on port 443 to public addresses, with no redirects, cookie jar or stored credentials.
- Webhook actions are displayed only and never delivered. There is no files API.

Trust model
- Repository: a static JSON file over HTTPS, fetched without cookies, cache, credentials or redirects; invalid, expired or oversized data is rejected. The official repository (https://qtmleap.github.io/Interceptor-Plugins/repository.json) is added after you agree to the data-use notice. No remote catalog request is made before that.
- Hash check: downloaded bytes are checked against the listed SHA-256. This does not prove who published the plugin.
- Optional Ed25519 signature: a new signing key is never trusted automatically. You pin it only by entering its full fingerprint.
- Unsigned or unpinned repositories are shown as unverified and need an extra acknowledgement.
- Approval applies to one exact content revision. Changed content needs a new approval. Approving or revoking stops capture; reconnect manually.

Test runs
- Run Test executes the script once in an embedded QuickJS engine against synthetic data. Returned actions are displayed and never sent.

Quick test
1. Agree to the data-use notice, then open Settings > Plugins.
2. Open a package from the official repository and install it.
3. Read its source, then run a test with synthetic data.
4. Turn on Enabled and check the approval screen: targets, readable data, body changes, and external destinations with the warning. Cancel or confirm.

Not in this build: editing plugin source in the app and webhook delivery.

## Japanese build notes

Interceptor 1.1.0（TestFlightベータ）- テスト内容

プラグイン（設定 > プラグイン）
プラグインは、リポジトリや読み込んだファイルから追加するJavaScriptです。一覧の確認、ソースの閲覧、合成データでのテスト、実際に取得する通信への使用の承認ができます。インストールや読み込みだけでは通信に対して何も実行しません。

承認したプラグインにできること
- アプリのパケットトンネル内で、宣言したホスト・メソッド・パス・ステータスに一致する取得中のHTTPS通信にだけ、同意が有効な間のみ実行します。
- 読み取れるのは、承認画面に表示されたメタデータ、ヘッダー、クエリ、JSON本文だけです。
- 承認画面に表示されている場合は、リクエストやレスポンスのJSON本文を変更できます。
- 読み取りを許可した認証情報を含むデータを、外部ホストへ送信できます。送信先はすべてプラグインの`outbound`で宣言する必要があり、承認前に警告とともに表示します。
  - `Interceptor.send`は、宣言されたURLそのものへ、宣言されたヘッダーだけを付けてGETします。
  - `fetch`（response.onLeaveのみ）は、宣言されたスキーム・ホスト・ポート・方式（GET/POST/PUT）にだけ接続できます。パス、ヘッダー、JSON本文はスクリプトが決めます。それ以外は拒否し、何も送信しません。
- 外部通信はHTTPS（443番）で公開アドレスにだけ接続し、リダイレクト、Cookieの保存、保存済み認証情報は使いません。
- Webhookのアクションは表示するだけで送信しません。ファイルAPIはありません。

信頼
- 公式リポジトリはデータ利用の説明に同意した後に追加します。同意前にはリモートのカタログ取得を行いません。
- SHA-256ハッシュで一覧との不一致を検出しますが、公開者は証明されません。
- Ed25519署名の鍵は自動では信頼せず、フィンガープリント全体の入力でのみ固定します。署名なし・鍵未固定は追加の確認が必要です。
- 承認は特定の内容（リビジョン）にのみ適用します。内容が変わると再承認が必要です。承認や取り消しでキャプチャは停止します。

手順
1. データ利用の説明に同意し、設定 > プラグインを開く。
2. 公式リポジトリのパッケージを開いてインストールする。
3. ソースを確認し、合成データでテストする。
4. 「有効」をオンにし、承認画面の対象、読み取れるデータ、本文の変更、外部の送信先と警告を確認して、キャンセルまたは承認する。

未対応: アプリ内でのソース編集、Webhook配信。

## Publication evidence

The app declares C617.1 for the catalog file metadata checks inside its own container. The build test requires the bundled QuickJS notice to match the pinned upstream MIT license. Native release and distribution evidence is recorded in `docs/automation/foundation-ledger.md` and the external release artifacts.

Current Apple review considerations: plugin source is visible in the app; scripts are downloaded from repositories the user adds, including the official one, and after per-revision approval they can read and change captured traffic and send it to declared hosts. This build does not add universal links to individual scripts, publisher accounts, content-reporting services or per-script age gating. Do not claim that those are implemented or that Apple has preapproved this interpretation of Guidelines 2.5.2, 4.7 or 5.4. External beta distribution is subject to Apple review.
