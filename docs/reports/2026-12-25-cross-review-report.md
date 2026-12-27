# Interceptor Cross-Review & Brush-Up Execution Report

- **Date**: 2026-12-25
- **Base Commit**: `371c677` (`Interceptor` `master`), `0096c1b` (`Mudmouth` `master`)
- **Reviewers**: Lead (Neon) + Opus (`claude-opus-5-6`) + Astra (`gpt-6.3-astra`)
- **Individual Reports**:
  - [2026-12-25-review-neon.md](./2026-12-25-review-neon.md)
  - [2026-12-25-review-opus.md](./2026-12-25-review-opus.md)
  - [2026-12-25-review-astra.md](./2026-12-25-review-astra.md)
  - [2026-12-25-cross-review.md](./2026-12-25-cross-review.md)

## 3-Agent Score Summary (10-Point Scale)

| Dimension | Neon | Opus | Astra | Mean |
|---|:---:|:---:|:---:|:---:|
| 1. Core Functionality | 3.0 | 4.0 | 3.5 | **3.5** |
| 2. Domain Differentiation | 6.5 | 7.5 | 7.5 | **7.2** |
| 3. UX / UI & Onboarding | 4.5 | 5.5 | 5.5 | **5.2** |
| 4. Security / Privacy / Review Readiness | 6.0 | 5.0 | 3.0 | **4.7** |
| 5. Stability / Performance / Tunnel Constraints | 4.0 | 4.5 | 4.5 | **4.3** |
| 6. Engineering Foundation & Maintainability | 4.5 | 5.0 | 6.0 | **5.2** |
| **Overall** | **4.5** | **5.0** | **5.0** | **4.8** |

---

## Execution Checklist (Non-UI: `UI: No`)

> **Verification on `feat/brushup-and-ui` (2026-12-25).** The `Interceptor` commit hashes below belong to `backup/master-brushup` and are not in this branch; the checkboxes reflect what the source tree based on `8515972` actually contains. `Mudmouth@91a3928` and `Mudmouth@f480ac4` are not in the pinned revision either, which carries commits `9a409c3` and `01a53c4` with the corresponding subjects. `Mudmouth` changes and test counts were not re-audited.

### P0 — Build Recovery, CVEs & PKI/Keychain Hardening
- [x] [P0-1] Replace dead `qtmleap/swifty-logger` with `qtmleap/SwiftyLogger@2.1.1`, bump `swift-nio` (`2.106.1`) & `swift-nio-ssl` (`2.39.1`), lower deployment target to iOS 17.0, update CI/README/UI tests (Cost: M / ~4h) — (`Mudmouth@91a3928`, `Interceptor@4635920`)
- [x] [P0-2] Harden `Mudmouth` X.509 leaf/CA issuance, remove private key DER from `CertificateView`, fix Keychain transient error overwrite & rollback, add 27 `MudmouthTests` (Cost: M / ~4h) — (`Mudmouth@91a3928`)

### P1 — Core Integrity, Consent Lifecycle & Tunnel Efficiency
- [x] [P1-1] Unify capture host catalog between `Interceptor` (`Tuberose.options`) and `PacketTunnel` (`matchDomains`), eliminating 5-vs-9 drift and removing unproxied/auth hosts (`accounts.nintendo.com`) (Cost: S / ~1h) — (`9a18a5c`)
- [x] [P1-2] Fix `AppDelegate.tuberose` cold-launch notification race in `Interceptor/Interceptor.swift` (Cost: S / ~0.5h) — (`9a18a5c`)
- [x] [P1-3] Gate Keychain token load/migration on consent, stop `X509Proxy` and clear in-memory tokens on `withdrawCaptureConsent()`, and add error-propagating token/history deletion APIs on `Tuberose` (Cost: S / ~1.5h) — (`9a18a5c`)
- [ ] [P1-4] Replace 0.25s `Timer` polling in `PacketTunnel/PacketTunnelProvider.swift` with event-driven Darwin notification + `handleAppMessage` + serialized shutdown guard — **Not on this branch**: `installMonitor` still polls with a 0.25s `Timer`, and there is no Darwin notification path.

### P2 — Performance, Memory Safety & Determinism (Visual-Preserving)
- [x] [P2-1] Fix `AccessToken.id` (`host` instead of `aud`), compute `AccessToken.expiresIn` from `record.capturedAt` (preventing foreground expiry extension), optimize `Tuberose.refreshTokensFromRecords()` to query only token-bearing hosts with bounded `fetchLimit` and skip redundant Keychain writes (Cost: S / ~1.5h) — (`9a18a5c`)
- [ ] [P2-2] Fix `CodeView.swift` (`[weak self]` / cancelable `Task`, implement `updateUIViewController`, remove unused `TreeSitterJavaScript*` imports) — **Partial**: the first two are present; the `TreeSitterJavaScript*` imports remain.
- [x] [P2-3] Fix `RecordsView.swift` deterministic `capturedAt` descending sort and `RecordView.swift` duplicate-safe `ForEach` identity (Cost: S / ~0.5h) — (`9a18a5c`)
- [ ] [P2-4] Fix `HomeView.swift` `Task(priority: .background)` MainActor inversion, `VPNSetting.swift` in-flight toggle race guard, and `ContentView.swift` `.iOS(.v18...)` introspect version range — **Partial**: the toggle guard is present and `HomeView` has no such task, but `Tuberose.didBecomeActiveNotification` still uses `Task(priority: .background)` and `ContentView` still uses `.iOS(.v18)`.

### P3 — Lint, Fastlane, CI Hygiene & File-Size Compliance
- [ ] [P3-1] Fix `.swiftlint.yml` (`xcluded:` -> `excluded:`, remove invalid `anyobject_protocol`, keep 4 SwiftUI perf guardrails), fix `fastlane/Fastfile` `readonly` boolean bug, safely backup/restore `$HOME/.netrc` in `.github/workflows/ios.yml` `if: always()`, and split `InterceptorUITests.swift` into 4 files under 400 lines each — **Partial**: the `.swiftlint.yml` fixes are present; the `readonly` and `.netrc` code they refer to does not exist on this branch; the UI test split is **not** here (`InterceptorUITests.swift` and `AutomationUITests.swift` both exceed 1,000 lines). The earlier "Go" re-review does not apply to this branch.

---

## Deferred UI Consultation Queue (`UI: Yes`)

| # | Item | Problem | Status | Priority | Cost / Effort |
|---|---|---|---|---|---|
| 1 | `CodeView` copy / share / non-JSON body viewer | `isSelectable = false` blocks copying response bodies; non-JSON/array/text/Hex bodies cannot be viewed | **Implemented** (toolbar local-only 120s expiring Copy + `ShareLink` + toast; JSON array/UTF-8/64 KiB hex dump; off-main gzip inflation capped at 4 MiB; 512 KiB JSON highlight cap) | P2 | M / ~0.5d |
| 2 | `TokenList` locked placeholders, translations & masking | `.disabled(true)` locked rows risk Guideline 2.1; `"ENABLED"`/`"DISABLED"` untranslated in Japanese; plaintext token display | **Implemented** (removed locked placeholders, fixed `LocalizedStringKey`, default bullet mask + eye reveal toggle + local-only expiring Copy + toast + destructive Delete Token with confirmation dialog) | P1 | M / ~0.5d |
| 3 | Unconsented "Delete All Data" flow | After withdrawing consent, users must re-consent to delete saved history/tokens | **Implemented** (destructive "Delete Saved Data" with confirmation dialog + toast on both `DataUseConsentView` and Privacy screen) | P1 | S / ~2h |
| 4 | `RecordsView` search, metadata & Dynamic Type | No search/filter, no timestamp, fixed 14pt font | **Implemented** (`.searchable`, Dynamic Type semantic fonts + `.monospacedDigit()`, capture timestamps) | P2 | M / ~1d |
| 5 | `NavigationView` -> `NavigationStack` | Deprecated `NavigationView` used in `ContentView` | **Not implemented on this branch** (both tabs in `ContentView` still use `NavigationView` with split-view introspection) | P2 | S / ~2h |
| 6 | `Mudmouth` `FirstLaunchView` / `ConfigurationView` `App-prefs:` replacement | Private `App-prefs:` URL scheme carries App Review rejection risk | **Implemented** (`Mudmouth@f480ac4`, replaced with `UIApplication.openSettingsURLString`) | P1 | S / ~2h |
| 7 | Apple TN3120 / Guideline 5.2.2 policy decision | Local proxy inside Packet Tunnel is unsupported per TN3120; third-party service auth terms | **Pending product/policy decision** before public App Store submission | P0 | Policy |
