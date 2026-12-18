# Testing changes

Run the smallest check that covers your change while iterating. A full shell run can take 15–18 minutes; it is not a prerequisite for starting work. For an unchanged commit, check its existing CI result instead of repeating the run. CI still runs every shell script and the dashboard suite on PRs.

Use Bash, Git and `jq` for the shell tests, and Rust/Cargo for the dashboard. The tests stub GitHub API calls and Pi; you do not need GitHub credentials, a model login, or an installed extension. A few tests use real Git against local repositories, and some offline credential-helper checks use `gh` if it is available.

## Pick a check by change

| If you changed… | Start with… |
| --- | --- |
| Verdict wording or posting policy | `bash tests/verdict.sh` and `bash tests/post-decision.sh`; include `bash tests/flow.sh review` for CLI wiring |
| Findings, round records, or loop rules | `bash tests/records.sh`, `bash tests/rounds.sh`, or `bash tests/loop.sh`, depending on the rule |
| Default model or setup diagnostics | `bash tests/model-label.sh` for display labels; `bash tests/flow.sh smoke` and `bash tests/flow.sh doctor` for CLI behavior |
| Status, polling, or shepherd | `bash tests/status.sh`, `bash tests/poll.sh`, or `bash tests/shepherd.sh`, respectively |
| Merge check (mergeability gate, notice) | `bash tests/flow.sh merge`; `bash tests/rounds.sh` for the loop-check lift |
| Clone, lock, or worktree handling | `bash tests/clones.sh`, `bash tests/state.sh`, or `bash tests/worktree.sh`; add `bash tests/flow.sh worktree` for the review lifecycle |
| Dashboard | `cd dash && cargo test --locked`; use `--test <target>` for a specific integration test binary (e.g. `--test render`). For CLI JSON changes, run `GH_PR_REVIEW_DASH_CONTRACT=require cargo test --locked --test contract` in `dash/`. |

`flow.sh` groups run independently. List them with `bash tests/flow.sh --list` and pass one at a time:

| Group | Coverage |
| --- | --- |
| `smoke` | Two-pass review, posting, and which default model reaches Pi |
| `auth` | Account selection, GitHub Enterprise, and credential scoping |
| `review` | Review options, first-round records, prompts, and posting choices |
| `loop` | Loop checks, forced rounds, and history checks |
| `rounds` | Later rounds, marker round trips, and posting against the reviewed commit |
| `worktree` | Review lifecycle with real Git, local clones, shared worktrees, and locks |
| `doctor` | Preflight diagnostics and `--default-model` |
| `sandbox` | Pre-post safeguards with real Git in a fresh checkout |
| `merge` | The merge check: which merge states stop a run, the notice to the author, retries and overrides |

Run `bash tests/flow.sh` without arguments to verify all flow groups when a change touches the shared harness or crosses several groups. On macOS, `GH_PR_REVIEW_TEST_BASH=/bin/bash bash tests/flow.sh <group>` runs the CLI under the system Bash 3.2. `TEST_BASH=/bin/bash /bin/bash tests/hold-lane.sh` reproduces the dedicated macOS CI check.

## Full regression

To reproduce the shell and dashboard test commands in [CI](../.github/workflows/ci.yml) from the repository root:

```bash
for t in tests/*.sh; do bash "$t" || exit 1; done
(cd dash && INSTA_UPDATE=no GH_PR_REVIEW_DASH_CONTRACT=require cargo test --locked)
```

For formatting and lint commands, see the CI workflow and the [dashboard developer guide](../dash/README.md).
