# CI change scope

The `Change Scope` job in `.github/workflows/integration.yaml` decides which jobs a change needs. It
diffs the changed files with `git diff --name-only --no-renames` and has two outputs.

| Output | `true` when | Gates |
| --- | --- | --- |
| `code_changed` | any file is not documentation | `Unit Tests` (macOS) |
| `fixture_changed` | a file is under `tools/traffic-fixture/` or is one of the two workflows | `Traffic Fixture` |

Documentation means `docs/**`, `*.md`, `LICENSE*` and issue / pull request templates. Swift files and
anything under the app, extension, test, package, `fixtures/`, `examples/` or `scripts/` directories
always count as code, including Markdown there.

The classifier fails open: a manual run, an unreachable base, a git error or an empty diff runs
everything. `Commit Lint` and `Workflow & Policy` are never gated.

A skipped job means the tests were **not executed**; it does not mean they passed. The TestFlight merge
verifier requires `Unit Tests` to succeed on the PR head, so a documentation-only merge is not uploaded.
