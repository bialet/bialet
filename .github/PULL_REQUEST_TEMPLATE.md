## What changed

<!-- One or two sentences. The diff says how; this says what and why. -->

## Why

<!-- The problem this solves. Link the issue if there is one: Closes #123 -->

## Checks

- [ ] `make check` passes locally (the pre-commit hook runs it, but only on the machine that commits)
- [ ] New or changed behavior has a test in `tests/run.sh` or `tests/_tests/`
- [ ] C sources are formatted (`clang-format -i --style=file <files>`)
- [ ] Docs updated for anything a user can observe
- [ ] No new runtime dependency

## Notes for the reviewer

<!-- Tradeoffs, alternatives rejected, or parts you are unsure about. -->
