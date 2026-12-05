# CLAUDE.md

Rules for an agent that works in this repository. CONTRIBUTING.md also applies.

## Gates

CI (`.github/workflows/ci.yml`) runs these commands on macOS with Xcode 16. CI has no install step.

```bash
swift build
swift test
```

- Run all gates before each commit and push. Do not merge while CI is red or running.
- If the link step fails with `ld: unknown option`, a `swiftly` toolchain is first in `$PATH`. Use `make build` and `make test`. They run `xcrun swift`.
- `.claude/hooks/fast-gates.sh` runs the `fast` command of `.brigade/config.yaml` (`swift build`) before `git commit` and `git push`. It blocks the call when the command fails. It does not run `swift test`. Run the tests yourself.
- When `swift` is not installed (for example, on a Linux cloud box), the hook prints a "not run here" note and does not block. Then CI is the only gate. Say so in the commit message.
- Change gate commands in `.brigade/config.yaml` only.

Reason: 2 of the last 58 CI runs failed. Both were the same compile error in `BudgetEnforcer.swift` (`type 'Self' has no member 'micros'`), on PR #14 and then on `main` (run 43294578193). `swift build` finds it locally.

## Merges

- Wait until each check of the pull request is complete and green. Then merge.
- Merge one pull request at a time. Rebuild the next one on the new `main` before you merge it.

Reason: 9 of 21 merged PRs merged while the `test` check was still running. On 2026-11-12, seven PRs (#10 to #16) merged in 4 minutes. PR #14 merged 34 seconds before its `test` check failed, and `main` did not build.

## Numbers in documents

Each number in a doc, CHANGELOG or commit message must come from a file or a command run in the session. Put the file path or the command next to the number.

Reason: three changes removed or corrected claims: PR #1 ("Remove unverified production and cost-savings claims"), PR #4 ("correct the Shelfie origin") and the commit "Describe the budget cap accurately in comments".

## Documents

Write documents in ASD-STE100 Simplified Technical English. Use a mermaid diagram when a document shows a flow.
