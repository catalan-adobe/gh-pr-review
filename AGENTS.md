# Working in this repository

- Do not run the full test suite when starting a session or as a routine local check. Use CI results for the unchanged commit when available, and run the tests for the code you changed. See [the testing guide](docs/testing.md) for commands.
- For review-flow integration tests, use `bash tests/flow.sh --list` to pick a group. Run the full flow when changing the shared test harness or reviewing a change that affects several flow groups. Keep all groups enabled in CI.
- Report which checks ran and any failures. Do not present a focused run as full-suite verification.
