---
name: release
description: >-
  Cuts a Bialet release end to end: preflight, semver decision, CHANGELOG and
  BIALET_VERSION bump, the local test gate on macOS (make check, check-mingw),
  a scoped security audit of the diff since the last tag, merge to main,
  annotated vX.Y.Z tag, verification of the GitHub release workflow (assets,
  SHA256SUMS, Homebrew, Docker, PPA, docs), local `make install`, and syncing
  the bialet-app-builder skill in the sibling ../skills repo. Use only in the
  bialet/bialet repository, when the user asks to release, cut or publish a
  version, bump BIALET_VERSION, or tag a new release. Do not use for CHANGELOG
  edits alone, for feature work, or in any other repository.
metadata:
  repo: bialet/bialet
  requires: git, gh, make, a C toolchain
  optional: docker (crossplatform mirror), mingw-w64 (Windows syntax gate)
---

# Release Bialet

Execute the phases in order. Each phase has a pass condition; do not enter the
next one until it holds.

Commands assume the repository root and a POSIX shell. Keep `VERSION` in the
shape `1.2.30` (no `v`) and `PREV` at the last released tag.

## Hard rules

1. Never bump, commit, tag, or push before the user explicitly confirms the
   target version. Propose the version, show the semver reasoning, wait.
2. `vX.Y.Z` must equal `BIALET_VERSION`, and the tagged commit must already be
   an ancestor of `origin/main`. The `Guard` job in
   `.github/workflows/release.yml` enforces both and fails the run otherwise.
3. Never force-push. Never move, delete, or re-create a published tag or
   release without explicit approval. A wrong tag means a new patch version.
4. Stop on red tests. Stop on a confirmed high or critical security finding.
   The only way past a red job is a rerun that proves the runner caused it.
5. Never release from a dirty worktree. A stale `_db.sqlite3` is gitignored but
   breaks tests; `make clean` and `find . -name "_db.sqlite3*"` are your
   friends when one fails for no obvious reason.
6. Any subagent used along the way never commits, tags, or pushes. You do.

## Phase 0 — Preflight

```bash
git fetch origin --tags --prune
git status --short
git branch --show-current
git log --oneline -1
git rev-parse --short main origin/main
git describe --tags --abbrev=0
git tag --sort=-v:refname | head -5
gh auth status
```

Pass condition:

- `git status --short` prints nothing.
- You are on `main`, and you know how far it is ahead of `origin/main`
  (`git log --oneline origin/main..HEAD`).
- `PREV=$(git describe --tags --abbrev=0)` is the last release.
- No tag for the target version exists yet (`git tag -l "v$VERSION"` is empty);
  an existing tag is a stop.
- `gh auth status` reports a working `github.com` login with `repo` scope.

The release commit is authored on a short-lived `release/X.Y.Z` branch cut from
`main` and fast-forward merged back into `main`. Record that path and confirm it
with the user before pushing anything.

## Phase 1 — Version decision

```bash
grep -n 'BIALET_VERSION' src/bialet.h
PREV=$(git describe --tags --abbrev=0)
git log --oneline "$PREV"..HEAD
git diff --stat "$PREV"..HEAD
```

Pick the bump from what the diff actually does:

| Bump  | Trigger                                                             |
| ----- | ------------------------------------------------------------------- |
| major | Breaking change to Wren API, CLI flags, HTTP/DB behaviour, or the file layout. Requires explicit approval. |
| minor | New user-facing feature, new Wren API surface, new CLI flag.        |
| patch | Fix, docs, performance, CI, dependency bump, internal refactor.     |

Show the user the version, the bump class, and the two or three commits that
justify it, then wait for confirmation.

Require full CHANGELOG coverage before bumping: every user-visible change since
`PREV` needs a bullet. Walk `git log "$PREV"..HEAD` commit by commit and match
each one to a line. Internal refactors that change nothing observable stay out.

Cut the release branch from `main`, then apply the bump:

```bash
git switch main && git pull --ff-only origin main
git switch -c "release/$VERSION"
```

1. `src/bialet.h`: change the `#define BIALET_VERSION "X.Y.Z"` string only.
2. `CHANGELOG.md`: insert a new section directly under the intro paragraph,
   collecting the entries:
   `## X.Y.Z — YYYY-MM-DD` (em dash U+2014, ISO date, today).
   Subsections in this order, only the ones with content: `### Added`,
   `### Changed`, `### Fixed`, `### Removed`.
   If an `## Unreleased` section is already there, rename it to the new version
   and date instead of adding a second section above it.
3. `docs/conf.py` needs no edit: it reads the version from `src/bialet.h` and
   the date from the newest `##` heading in `CHANGELOG.md`.
4. Sweep `docs/` for stale version strings and decide each one:

   ```bash
   grep -rn 'v[0-9]\+\.[0-9]\+\.[0-9]\+' docs/ | grep -v conf.py
   ```

   `docs/` derives the version at build time, so leave illustrative paths
   alone: the `v1.2.x` release directories in `docs/hosted-deployment.md` are an
   example layout, not a claim about the current release. Update only a string
   that would be wrong for the reader, such as prose that names the version
   being installed today.

```bash
git add src/bialet.h CHANGELOG.md docs
git commit -m "chore(release): bump to X.Y.Z"
git show --stat HEAD
```

Pass condition: one commit, `chore(release): bump to X.Y.Z`, touching only the
version and the changelog (plus any stale doc string). Do not tag yet.

## Phase 2 — Tests on every platform

**Run the one local gate, and do not tag if it prints any `FAIL`:**

```bash
tools/check_release.sh          # or: make check-release
```

It runs every CI job through the same `tools/ci/*.sh` scripts and base images:
macOS arm64 on the host, the three Ubuntu x86_64 matrix legs, Ubuntu 22.04
arm64 natively, the static/mimalloc release configuration, the **GCC**
ASan+UBSan build, MinGW syntax, the **Windows static build under Wine**, musl +
Alpine smoke, and the Docker image build. It takes a while. Its final summary
is the gate; paste it into the release notes.

Running a subset is not the gate. 1.4.5 and 1.4.6 were tagged after a clang-only
sanitizer build (which cannot see GCC's `-Werror=stringop-truncation`) and
without the Wine suite, and both failed after the tag. The individual commands
below are for debugging a failing job, not for deciding whether to tag.

The host pieces are:

```bash
make clean && make
make check
make check-mingw
```

`make check` runs `check-wren-inc` (embedded Wren `.inc` files match a fresh
regeneration), `tests/run.sh`, `bialet -T tests/`, and `check-examples`.
`make check-mingw` compiles every source with `-fsyntax-only` for `_WIN32` and
skips cleanly when MinGW or the SQLite/curl/OpenSSL target headers are absent.

Linux x86_64 mirror. **Required when Docker is running, not optional:** clang
on macOS does not diagnose GCC-only warnings, and a `-Wformat-truncation` in
`bialet init` tagged 1.3.0 with a scaffold that Linux x86_64, Linux arm64 and
the Docker job all refused to compile. The release then never published.

```bash
docker info > /dev/null
tools/crosscompile.sh linux
```

That produces `build/bialet` for Linux in an `ubuntu:22.04` container. It cannot
run on the macOS host, so also build and run the suite inside an Ubuntu
container with the test dependencies (build-essential, libsqlite3-dev,
libcurl4-openssl-dev, libssl-dev, curl, sqlite3, python3):

```bash
docker run --rm -v "$PWD:/src:ro" ubuntu:24.04 bash -c '
  apt-get update -qq && apt-get install -y -qq build-essential libsqlite3-dev \
    libcurl4-openssl-dev libssl-dev python3 curl sqlite3 >/dev/null
  mkdir /w && cp -a /src/. /w && cd /w && make -j4 && \
  ./tests/run.sh ./build/bialet 127.0.0.1 7711 && ./build/bialet -T tests'
```

A build-only pass is not a substitute for the suite; an unrunnable platform
(Windows without Wine, Linux without Docker) is a gap to state in the release
summary.

Honest matrix:

| Platform              | Local gate (`check_release.sh`)                        | CI                        |
| --------------------- | ------------------------------------------------------ | ------------------------- |
| macOS arm64 (host)    | `make check` + `check-mingw`                           | suite                     |
| Linux x86_64          | Ubuntu 24.04 container, full suite + `-T`              | suite                     |
| Linux arm64           | Ubuntu 22.04 container, full suite + `-T`              | suite                     |
| Linux musl            | Alpine container build                                 | musl job                  |
| Sanitizers            | Ubuntu 24.04 **GCC** ASan+UBSan, `-T`, docs examples    | sanitizer job             |
| Windows x86_64 (Wine) | MinGW static build + full suite under Wine             | cross-compile + Wine suite |

The authoritative runs are the workflow jobs. The `release` job `needs` every
platform job, so a red suite blocks publication before any asset is published.
The tag, however, is already pushed by then, which is why the local gate comes
first: a broken build caught here costs a reset, not a patch release.

Known-environmental, not waivers: `tests/run.sh` skips two tests on a `.exe`
target (nested relative import, `folder.wren` symlink) because Wine does not
reproduce them, and the macOS runner sets `BIALET_SKIP_CRON_RELOAD_TEST=1`
because FSEvents delivery is flaky there. Both are printed as skipped. Any
other skip or failure is a real problem.

## Phase 3 — Security audit of the diff

Load the `security-audit` skill (`skill` tool, id `security-audit`) in
guidance/scoped mode: review, not a full codebase audit. Run it against the
release commit, so the scope is exactly:

```bash
git diff "$PREV"..HEAD
```

Rules for this pass:

- Guidance and review of this diff only. Not a full audit, no report artifacts,
  no `AUDIT.md`, unless the user asks for a full audit.
- Every candidate finding needs a boundary (where untrusted input enters), the
  affected principal and resource, and a concrete result (what an attacker
  gains). A checklist item with no boundary is not a finding.
- Report confirmed findings with severity; medium and low get a recommendation,
  not a blocked release.

High-risk areas in this codebase, check each one the diff touches:

- Path resolution and the static-file handler in `src/server.c` (traversal,
  `..`, encoded separators, symlinks).
- `realpath()` containment, and the denial of `_`/`.` prefixed files and
  directories (must be 403/404, never a served file).
- Routing, including `.wren` handlers resolved from a folder name and the
  deepest-match walk.
- SQL construction from Wren (backtick-delimited statements with `?`
  placeholders are prepared; concatenated strings are not) and anything
  interpolated into a statement.
- Session and cookie handling (flags, signing, rotation, fixation).
- Outbound `Http` calls (URL and header injection, redirect and TLS handling).
- Uploads and multipart parsing (size limits, filename handling, temp paths).
- Response headers (injection through reflected values, missing `nosniff`).
- `--secret-key-file` handling and what may end up in logs or dumps.
- TLS and proxy assumptions documented in `docs/deployment.md`.

Pass condition: no confirmed high or critical finding. Everything else is
written into the final report with severity and a recommendation.

## Phase 4 — Land on `main` and let CI/release publish

```bash
git fetch origin --tags --prune
git switch "release/$VERSION" && git status --short
git switch main
git pull --ff-only origin main
git merge --ff-only "release/$VERSION"
```

If `--ff-only` refuses because `main` moved, merge `origin/main` into the
release branch, re-run the gate, and try again. Then, after explicit
confirmation:

```bash
git push origin main
# CI runs the full matrix on the bump commit. When it finishes green, the
# Release workflow is triggered by workflow_run, creates the annotated tag
# vX.Y.Z after all builds/smoke tests pass, and publishes the release.
```

Do **not** push a tag manually on the normal path: the tag is created by the
Release workflow only after CI and the builds succeed. If CI fails on the bump
commit, fix it and push another `chore(release): bump to X.Y.Z` commit (the
Release workflow only triggers for a bump commit whose subject matches
`chore(release): bump to X.Y.Z`). To recover an existing tag or republish:

```bash
gh workflow run release.yml -f tag=vX.Y.Z   # existing tag
# or, on main with the release-bump commit as HEAD and the tag absent:
gh workflow run release.yml
```

Manual tag pushes still work but the pre-push hook refuses them until the local
gate marker matches and GitHub CI on the commit is green.

Pass condition: `origin/main` contains the bump commit, the tag is annotated
(`git cat-file -t vX.Y.Z` prints `tag`), and its message is `bialet X.Y.Z`.

## Phase 5 — Verify the GitHub release

```bash
gh run list --workflow=release.yml --limit 5
RUN=$(gh run list --workflow=release.yml --limit 1 --json databaseId --jq '.[0].databaseId')
gh run watch "$RUN" --exit-status --compact
gh run view "$RUN" --json jobs --jq '.jobs[] | "\(.name): \(.conclusion)"'
```

Every job must be `success`, and these must all appear:

- `Lockfile / Verify actions.lock`
- `Guard`
- `Linux x86_64`
- `Smoke test Linux (24.04)`
- `Linux arm64`
- `macOS arm64`
- `Windows x86_64`
- `Docker image`
- `Create GitHub Release`
- `Package managers / Render manifests`, then `Package managers / WinGet`,
  `/ Scoop bucket`
- `PPA / upload (<distro>)`, one per supported Ubuntu release
- `Documentation / build` and `Documentation / deploy`

`PPA / lockfile` reports `skipped` on a tag push by design: it only runs on
`workflow_dispatch`. For a prerelease tag the PPA upload jobs are skipped too,
and so is every package-manager job (neither registry carries a
prerelease). A package-manager job whose secret is not configured logs a warning
and skips its push without failing the run: that is expected until the
credentials in `packaging/README.md` exist.

Assets:

```bash
gh release view "v$VERSION" --json tagName,isDraft,isPrerelease,assets \
  --jq '{tag: .tagName, draft: .isDraft, prerelease: .isPrerelease, assets: [.assets[].name]}'
```

Expect exactly five entries, no draft:

- `bialet-vX.Y.Z-linux-x86_64.tar.gz`
- `bialet-vX.Y.Z-linux-arm64.tar.gz`
- `bialet-vX.Y.Z-macos-arm64.tar.gz`
- `bialet-vX.Y.Z-windows-x86_64.zip`
- `SHA256SUMS`

Checksums, verified locally:

```bash
D=$(mktemp -d)
gh release download "v$VERSION" --dir "$D"
(cd "$D" && shasum -a 256 -c SHA256SUMS)
rm -rf "$D"
```

Homebrew. The formula bump is `continue-on-error`, so it can be silently
missing; check it explicitly. The formula lives at the root of
`bialet/homebrew-bialet`.

```bash
gh api repos/bialet/homebrew-bialet/contents/bialet.rb \
  -H "Accept: application/vnd.github.raw" | grep -E 'url "|sha256 "'
```

Both the `url` (which must end in `refs/tags/v$VERSION.tar.gz`) and the
`sha256` must be the new release.

Docker:

```bash
docker buildx imagetools inspect "bialet/bialet:$VERSION" | head -3
docker buildx imagetools inspect bialet/bialet:latest | head -3
```

The second only for a stable release; a prerelease must not move `latest`.

Package managers (stable releases only; a prerelease skips both). These
jobs submit, they do not approve, so `success` means "accepted for review":

```bash
gh api "repos/microsoft/winget-pkgs/contents/manifests/b/Bialet/Bialet/$VERSION" \
  --jq .path
gh api repos/bialet/scoop-bialet/contents/bucket/bialet.json \
  -H "Accept: application/vnd.github.raw" | grep '"version"'
```

The WinGet path exists only after its pull request is merged, which for a first
submission takes a few days; the Scoop bucket updates as soon as the job pushes.

The `Documentation` jobs link the release assets with `verify_links`, so a
missing archive fails them instead of publishing a 404. Docs are not deployed
by a push to `main`: after later `docs/` edits, run the Documentation workflow
by hand.

On failure:

```bash
gh run view "$RUN" --log-failed
```

- External cause (flaky runner, expired secret, network): fix the cause, then
  `gh run rerun "$RUN" --failed`.
- Code defect: the tag is already public, so the fix ships as a new patch
  version through the same phases. Do not reuse the version.
- Re-creating a published tag or release needs explicit approval.

## Phase 6 — Local install and local skills

```bash
make install          # atomic swap into ~/.local/bin
command -v bialet     # must resolve to ~/.local/bin/bialet, not Homebrew's
bialet -v             # must print: bialet X.Y.Z
make installcheck     # optional: installs, then runs the suite against it
```

Then sync the companion skills repo, which is a sibling checkout at `../skills`
(remote `git@github.com:bialet/skills.git`):

```bash
cd ../skills
git fetch origin --tags
git pull --ff-only
git log --oneline -5
```

Read the new `CHANGELOG.md` entries for this release and update
`skills/bialet-app-builder/SKILL.md` with anything user-facing: new Wren API,
changed behaviour, new pitfalls, removed features. Keep that file's voice and
structure.

```bash
git add skills/bialet-app-builder/SKILL.md
git commit -m "skill: sync bialet-app-builder with Bialet X.Y.Z"
git push origin main
```

Commit and push that repository separately; nothing from it goes into this one.

Refresh the globally installed copy and prove it matches:

```bash
npx skills update bialet-app-builder -g -y
diff -r skills/bialet-app-builder ~/.agents/skills/bialet-app-builder
```

`diff` prints nothing on a match. If `update` cannot find the skill, reinstall:

```bash
npx skills add bialet/skills --skill bialet-app-builder -g -y
```

The global copy is symlinked into the agent directories (Claude Code, Copilot,
OpenCode, Zed), so no extra step is needed there.

## Checklist

| Phase | Pass condition                                                     |
| ----- | ------------------------------------------------------------------ |
| 0     | Clean tree, on `main`, no tag for the target version, `gh` logged in |
| 1     | `chore(release): bump to X.Y.Z` commit; version, changelog, docs agree |
| 2     | `make check-release` green: every CI/release job, including Wine and GCC sanitizers |
| 3     | No confirmed high or critical finding in `git diff PREV..HEAD`      |
| 4     | Bump commit on `origin/main`; annotated `vX.Y.Z` pushed             |
| 5     | All workflow jobs `success`; 4 archives + `SHA256SUMS` verified     |
| 6     | `bialet -v` prints X.Y.Z; `../skills` pushed; installed copy matches |

## Do not

- Bump, commit, tag, or push without a confirmed version.
- Tag a commit that is not on `origin/main`, or tag before `main` is pushed.
- Force-push, or move or delete an existing tag or release.
- Tag before the local suite is green.
- Release with a dirty worktree.
- Keep a release blocked on a medium/low security finding that the user has
  accepted in writing.
- Commit the `../skills` change into this repository.
