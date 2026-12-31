## Interceptor

### Automatic TestFlight deployment

`.github/workflows/deployment.yaml` uploads only after a genuine same-repository
pull request is merged into `develop` or `master`. A secret-free Linux
verifier requires the exact merge SHA, trusted PR checks, first run attempt and
current branch tip. Direct pushes, tags, manual runs, reruns and obsolete merges
cannot upload. The guarded lane repeats source checks immediately before upload.

The deployment job runs on `macos-15`. The pinned release runtime still requires a
self-hosted Xcode 27 runner, so uploads are currently refused (see SETUP.md).
It uses the protected `testflight` Environment's `TESTFLIGHT_` ASC, match password
and shared GitHub App credentials. The App issues separate Contents-read tokens
limited to `match` and `QuantumLeap`; neither token is stored in the repository.
The app and packet tunnel retain separate provisioning profiles. Signing is
read-only, builds use an immutable copy, and temporary keychain/dependency
credentials are restored after success, failure or interruption.

Both branches share one non-cancelling upload queue. The uploaded build number
exceeds the applicable remote/project/CI floor; successful uploads preserve a
`testflight-shipped-<merge SHA>` record artifact. CI never commits source changes.
See [SETUP.md](SETUP.md) for configuration, checks and upload-record handling.

PR checks are in `.github/workflows/integration.yaml`; its
`QUANTUMLEAP_READ_TOKEN` resolves only the private package before compilation.
Native code uses the latest stable QuantumLeap 1.0.1 at immutable revision
`4070b8707b824c3264f2cd1bb672a81aea8318a3`.

### Local development

Dependencies are not bundled. Xcode downloads remote Swift packages, and the
project expects a local Mudmouth checkout beside Interceptor:

The QuantumLeap package is private. Your GitHub account must have read access;
configure Xcode's GitHub account or a local Git credential before resolving it.

```text
development-directory/
  Interceptor/
  Mudmouth/
```

From the Interceptor directory, clone Mudmouth if it does not already exist:

```bash
git clone https://github.com/qtmleap/Mudmouth.git ../Mudmouth
git -C ../Mudmouth checkout 6f080477a774d46150b26922c51896308db4ccfe
xcodebuild -resolvePackageDependencies -project Interceptor.xcodeproj -scheme Interceptor
open Interceptor.xcodeproj
```

The revision above matches PR CI and TestFlight. It hardens certificate
authority storage and leaf certificates and requires SwiftNIO 2.101 or later, while keeping
QuantumLeap 1.0.1 compatible with Introspect 27.x. Keep the checkout on its development branch when editing Mudmouth;
record any dependency revision changes alongside the application changes.

To check simulator compilation without signing:

```bash
xcodebuild build -project Interceptor.xcodeproj -scheme Interceptor -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
```

This is a compile-only check. To run the app in Simulator, keep signing enabled
so the app's App Group entitlement is embedded; the unsigned build crashes when
opening the shared model container. Select a simulator in Xcode and run normally,
or use the following command with its UUID:

```bash
xcodebuild build -project Interceptor.xcodeproj -scheme Interceptor -destination 'platform=iOS Simulator,id=SIMULATOR_UUID' CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-
```

If another Xcode is selected globally, prefix the command with
`DEVELOPER_DIR=/Applications/Xcode-27.0.0.app/Contents/Developer` to use the
verified installation without changing the system selection. For unattended
public-package downloads that wait on Keychain authorization, add
`-packageAuthorizationProvider netrc` to the xcodebuild command.

On first use, approve the package build plugins in Xcode when prompted. For
unattended builds of these pinned dependencies, CI supplies
`-skipPackagePluginValidation` to avoid the interactive approval step.

The current test targets require an iOS 17.0 or later simulator. Testing the VPN
and traffic capture requires an iOS device and signing configured for the app
and PacketTunnel extension.

### Simulator smoke test

`InterceptorUITests/testSimulatorOnboardingAndNavigation` checks onboarding,
navigation, Auto Connect, history clearing, and relaunch. Run it on a dedicated
simulator because it clears the app's history:

```bash
xcodebuild test -project Interceptor.xcodeproj -scheme Interceptor -destination 'platform=iOS Simulator,id=SIMULATOR_UUID' -parallel-testing-enabled NO -only-testing:InterceptorUITests/InterceptorUITests/testSimulatorOnboardingAndNavigation CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-
```

Verified on an iPhone 17 Pro simulator with iOS 26.5 and Xcode 27.0 on 2026-10-04.
The test uses English UI labels. VPN traffic capture and real service tokens
remain device-only checks.

### Continuous integration

`.github/workflows/integration.yaml` runs on pull requests, pushes to `develop` and
`master`, and manual dispatch:

- `Commit Lint` and `Workflow & Policy` (actionlint, release contract tests, plist
  and AppIcon checks, SwiftLint, SwiftFormat) on `ubuntu-latest`.
- `Unit Tests` on `macos-15`: the automation package tests and `InterceptorTests`,
  with the pinned Mudmouth revision beside Interceptor and `Package.resolved`
  honored. It is skipped for documentation-only changes and fork pull requests.
  Test results and the log are uploaded only on failure and kept for one day.
- `Traffic Fixture` when `tools/traffic-fixture` or a workflow changes.

`InterceptorUITests` do not run in CI; run them locally.

CI requires the repository secret `QUANTUMLEAP_READ_TOKEN`, a GitHub token with
read access to `qtmleap/QuantumLeap`. For a dedicated CI credential, prefer a
fine-grained token limited to that repository with **Contents: read-only**.
Deploy keys are disabled for QuantumLeap. Fork pull requests cannot access the
secret; a maintainer must review and run their changes on a trusted branch.

## Contributors

- [zhxie](https://github.com/zhxie)
- [ultemica](https://github.com/ultemica)

## License

Interceptor is licensed under [the MIT License](/LICENSE).
