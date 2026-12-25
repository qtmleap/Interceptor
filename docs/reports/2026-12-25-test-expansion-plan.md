# Interceptor Test Expansion Plan

- **Date**: 2026-12-25
- **Base Commit**: `4635920` (`Interceptor` `master`), `91a3928` (`Mudmouth` `master`)
- **Skill**: `cross-review-test-expansion`

## Baseline Metrics
- **`MudmouthTests`**: 27 tests passing (15 certificate/SecTrust tests + 12 CA Keychain storage tests)
- **`InterceptorTests`**: 11 tests passing (JWT decoding, cookie parsing, 3-game token extraction, consent fail-closed, `X509Proxy` consent/restart, `MITM` start guard)
- **`InterceptorUITests`**: 4 simulator-runnable tests (`testExample`, `testHowToUseCanCloseAndReopen`, `testCaptureConsentLifecycle`, `testConsentDetailsLargeTextLandscape`, `testSimulatorOnboardingAndNavigation`) + 2 device-only tests; single file currently 491 lines (exceeds 400-line file-length and 350-line `type_body_length` limits)
- **Known Caveats**:
  - `CI=true` is required for `xcodebuild` package resolution on this host to skip `SwiftyLogger`'s SwiftLint build plugin download.
  - VPN traffic capture and physical Nintendo Switch App integration remain device-only.

---

## Prioritized Test Expansion Checklist

### Unit & Integration Tests (`InterceptorTests`)

#### P0 — Core Invariants, Security & Consent State Machine
- [x] [UT-P0-1] **Capture host catalog parity & auth-host exclusion** (`0a7133b`)
- [x] [UT-P0-2] **Pre-consent Keychain isolation & withdrawal cleanup** (`0a7133b`, `4b3c8ec`)
- [x] [UT-P0-3] **Explicit token & history deletion with error propagation** (`0a7133b`)

#### P1 — Token Extraction, Expiry Determinism, Performance & Boundary Inputs
- [x] [UT-P1-1] **`AccessToken.id` uniqueness & `capturedAt`-based expiry determinism** (`0a7133b`)
- [x] [UT-P1-2] **Newest-record precedence, malformed-record resilience & `fetchLimit` bound** (`0a7133b`)
- [x] [UT-P1-3] **HTTP header/cookie/JSON boundary & Unicode inputs** (`0a7133b`)
- [x] [UT-P1-4] **`RecordsView` deterministic sort & `CodeView` controller lifecycle** (`ae7f885`, `0a7133b`)

### UI, End-to-End & Production-Volume Load Tests (`InterceptorUITests`)

#### P0 — File-Size Compliance & Critical User Journeys
- [x] [UI-P0-1] **Split `InterceptorUITests.swift` under 400 lines per file** (`0a7133b` — all 4 files <= 247 lines)
- [x] [UI-P0-2] **SSL Proxying List parity & Settings navigation journey** (`0a7133b`)

#### P1 — Production-Volume UI Load & Performance Telemetry
- [x] [UI-P1-1] **Synthetic 250-record load & scroll/tab-switch telemetry** (`0a7133b`, `4b3c8ec`, `85e7c21`, `136f45e`) — Ephemeral in-memory `ModelContainer` (zero production store/consent mutation), Astra Test Review: **Go**

---

## Measured Final Results (iOS 18.6 Simulator, Xcode 27.2)

- **`MudmouthTests`**: **27 / 27 PASS** (`Mudmouth@91a3928`)
- **`InterceptorTests`**: **36 / 36 PASS** in 1.357s (up from 11; +25 new tests across `TuberoseLifecycleTests` and `TokenAndViewLogicTests`)
- **`InterceptorUITests`**: **6 / 6 simulator tests PASS** (including `testSSLProxyingListShowsCanonicalHostsOnly`, `testSimulatorOnboardingAndNavigation`, `testCaptureConsentLifecycle`, `testConsentDetailsLargeTextLandscape`, `testHowToUseCanCloseAndReopen`, `testLaunchPerformance`)
- **`InterceptorLoadPerfUITests` (250 synthetic records, 5 hosts × 50)**: **2 / 2 PASS**
  - `testSynthetic250RecordLoadAndInteractionLatency`: PASS (72.97s end-to-end; tab-switch avg 2.09s < 3.5s, list open < 5s, clear 250 records < 10s)
  - `testSynthetic250RecordMemoryAndCPUMetrics` (3 iterations):
    - Clock Monotonic Time: **21.040 s** avg (RSD 4.995%)
    - CPU Time: **4.789 s** avg (RSD 2.687%)
    - Memory Physical Delta: **+2.24 MB** avg (iteration 3: **+0.87 MB**, no leak)
    - Absolute Physical Memory: **80.95 MB** avg (Peak: **84.66 MB**)
    - Scroll Dragging & Deceleration Duration: **2.885 s** avg
- **Astra Post-Implementation Test Code Review**: **Go** (`85e7c21`)
