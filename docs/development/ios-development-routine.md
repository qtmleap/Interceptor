# Shared iOS development routine in Interceptor

Adopted from [qtmleap/devcontainers](https://github.com/qtmleap/devcontainers/tree/0ffa75dec05570817c499452ac6faf1c3413006c)
at `0ffa75dec05570817c499452ac6faf1c3413006c`. The iOS development skill is not copied into this
repository: read the [shared skill](https://github.com/qtmleap/devcontainers/blob/56aa71b390485245433fbe47ee69dc5e1faf3925/.agents/skills/ios-development/SKILL.md)
and its references at the pinned revision, and do not reinstall it here. Future
refreshes update the revision in these links and merge the marked
`development-orchestration` block in root `AGENTS.md`, preserving local
rules. Adoption does not install tools or grant additional release authority.

## Repository scope

Native iOS app in `Interceptor.xcodeproj`, with pure-Swift automation under `Packages/InterceptorAutomation`. Use the existing design/automation entry points.

`integration.yaml` runs commit lint, workflow/release policy and the unit tests (automation package and `InterceptorTests`); UI tests run locally, not on pull requests. Inspect the actual results and selected destinations before reusing evidence.

Uploads use `.github/workflows/deployment.yaml` after a verified merge. Existing release and signing gates remain authoritative.

## Applying the routine

- Root `AGENTS.md` holds the common parallel-work, review/session, Tailscale,
  UI and ASC policy. `CLAUDE.md` imports it for Claude Code.
- Use [the shared native skill](https://github.com/qtmleap/devcontainers/blob/56aa71b390485245433fbe47ee69dc5e1faf3925/.agents/skills/ios-development/SKILL.md) for its
  applicable native app scope; read its testing and release references when
  relevant. The repository scope above takes precedence over generic app
  examples. Apply checks to supported targets rather than inventing platforms.
- Keep the repository's existing mandatory gates and release route. The common
  internal-feature/external-RC timing defaults apply only where no stricter
  project policy exists.
- For documentation-only PRs, verify content, links and
  mandatory Git hooks. Native app binaries and simulator state are unchanged;
  this is no claim of native test success or release readiness. Let required CI
  run on the PR source rather than duplicating its unchanged full suites locally.
- Check release workflow triggers before merging: existing merge automation may
  distribute a build even for a documentation PR. This rollout opens a PR;
  merge timing remains with the repository's release process.
- ASC MCP handles App Review monitoring automatically; create no additional T3
  jobs, scheduled tasks or other agent-side polling. Rejection and release
  safeguards in the
  [shared follow-up reference](https://github.com/qtmleap/devcontainers/blob/56aa71b390485245433fbe47ee69dc5e1faf3925/.agents/skills/ios-development/references/app-review-followup.md)
  still apply.

## UI screenshots and OS coverage

Apply the [visual testing policy](https://github.com/qtmleap/devcontainers/blob/56aa71b390485245433fbe47ee69dc5e1faf3925/.agents/skills/ios-development/references/testing-policy.md)
for retained captures, matching references and baseline review on every selected
UI-test run.

The project contains 17.0 and 18.5 target settings. Resolve the effective app and UI-runner floor, pin a compatible 18.x minor (18.5 where required), and pair it with 26.x; do not assume every 18.x runtime is compatible.

## Remote screenshot sharing

When UI screenshots are captured remotely, follow the
[sharing workflow](https://github.com/qtmleap/devcontainers/blob/56aa71b390485245433fbe47ee69dc5e1faf3925/.agents/skills/ios-development/references/testing-policy.md#sharing-remote-screenshots).
Return actual tailnet image/viewer links, including baseline/current/diff when
comparing, and report client reachability and viewer expiry separately from
visual-test outcomes. Existing platform, release and access-control rules remain
in force. This adoption starts no viewer and claims no live URL.
