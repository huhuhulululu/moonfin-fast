# Agent rules for moonfin-fast (Vele)

These rules apply to every coding agent that works in this repository.

- Data: never put server URLs, tokens, user names, device ids or media titles in code, tests, fixtures, logs, commit messages or pull request text. Tests use the local mock servers under the test directory and synthetic data only.
- Language: Swift language mode 5. The code must compile with the Swift toolchain in CI and with current Xcode.
- Scope: change only the files your task allows. No new dependencies unless the task says so.
- Tests: every change that alters behaviour comes with tests. Core logic stays Foundation-only so it builds and tests on Linux.
- Commits: plain messages; no Co-Authored-By or session trailers; no URLs.
- Delivery: work on a branch and open a pull request. Do not push to main. The repository owner merges after real-machine acceptance.
