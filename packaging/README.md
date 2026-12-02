# Package managers

Bialet publishes one package per release to three Windows channels:

| Channel    | Command                                            | Package             |
| ---------- | -------------------------------------------------- | ------------------- |
| WinGet     | `winget install Bialet.Bialet`                     | `microsoft/winget-pkgs` |
| Chocolatey | `choco install bialet`                             | community.chocolatey.org |
| Scoop      | `scoop bucket add bialet …` / `scoop install bialet` | `bialet/scoop-bialet` |

All three point at `bialet-vX.Y.Z-windows-x86_64.zip`, the static `bialet.exe`
in a zip, and carry its SHA256 from the release's `SHA256SUMS`. There is no
installer to build: WinGet and Scoop link the executable into a directory that
is already on `PATH`, and Chocolatey shims it.

The WinGet manifests declare `ManifestVersion: 1.28.0`, the schema version
`microsoft/winget-pkgs` currently asks for. Bumping it is a one-line change per
file; validate the result against the matching
`https://aka.ms/winget-manifest.<kind>.1.28.0.schema.json` before releasing.

> The default-locale manifest declares `ManifestType: defaultLocale`, not
> `locale`. Winget finds the default locale of a multi-file manifest by that
> value alone: with `locale` the set counts as incomplete, and validation fails
> before any other check runs. Its schema is `…defaultLocale.1.28.0.schema.json`,
> not `…locale.…`. Both mistakes pass a naive YAML schema check, which is why
> `packaging/winget/Bialet.Bialet.locale.en-US.yaml` says so in a comment.
>
> Every file keeps its `# yaml-language-server: $schema=…` header. That comment
> is load-bearing: winget-pkgs rejects a manifest without it
> (`SchemaHeaderNotFound`) before it reads a single field, so the templates are
> submitted exactly as rendered, comments and all.

Chocolatey's nuspec validator wants `<licenseUrl>`, not the newer
`<license type="expression">` element: `choco pack` fails with
`CHCU0002: <license> elements are not supported in Chocolatey CLI` and the job
stops before the push. `choco` only runs on Windows, so the `Pack` step in
`packaging.yml` is the only validation this file gets; there is no local macOS
check for it.

The files in this directory are templates, rendered per release by
`scripts/render-packaging.sh` (`__VERSION__`, `__SHA256__`). They are not
published from here: `.github/workflows/packaging.yml` renders them into a
temporary directory and hands the result to each tool, so the version in a
manifest always comes from the tag being released, never from a stale commit.

Prereleases are skipped. Each registry keeps one version per package, and an RC
must not become what `winget install` or `choco upgrade` serves.

## One-time setup

Every channel is optional. A channel whose secret is missing logs a warning,
prints the rendered manifest and skips the push, so the first release after this
was added does not fail for a package that is not registered yet.

### WinGet

1. Create a [classic personal access token](https://github.com/settings/tokens)
   with the `repo` scope. Fine-grained tokens are not supported by
   `wingetcreate`; use a classic one.
2. Save it as the repository secret `WINGET_TOKEN`.

`wingetcreate submit` forks `microsoft/winget-pkgs` into the token owner's
account on the first run, pushes the three manifests to a branch and opens the
pull request. Nothing else is needed: the package identifier `Bialet.Bialet` is
created by that first PR.

The first submission is reviewed by a moderator, which takes a few days
typically. Later versions are merged by the validation pipeline alone once it
passes.

### Chocolatey

1. Create an account on [community.chocolatey.org](https://community.chocolatey.org/)
   and verify it. The package cannot be pushed by an unverified account.
2. Copy the API key from your account page and save it as the repository secret
   `CHOCOLATEY_API_KEY`.

The first push creates the `bialet` package, which goes through human moderation;
later versions usually clear faster, but every push is moderated. A rejection
arrives as a comment on the package page, not as a failed workflow run — the
push itself succeeds.

### Scoop

1. Create the bucket repository `bialet/scoop-bialet` with a `bucket/` directory
   and a README explaining the two commands users run. Scoop reads every
   `bucket/*.json` in it. Its default branch must be `main`: the release
   workflow pushes `HEAD:main`.
2. Add an SSH deploy key with write access, scoped to that repository only
   (Settings → Deploy keys, or `gh repo deploy-key add`), and save the private
   half as the repository secret `SCOOP_BUCKET_SSH_KEY`.

A deploy key is the same choice the Homebrew tap makes: it is scoped to one
repository, grants write to nothing else, and cannot expire the way a token can.
`SCOOP_BUCKET_TOKEN` is supported as a fallback for a bucket driven by a
personal access token instead — set one or the other, and the workflow prefers
the key.

A bucket of our own is what makes the release automatic: an entry in
`ScoopInstaller/Extras` is reviewed per version by that repository's
maintainers. If `bialet` is ever added to Extras, the manifest here is the one
to submit — `checkver` and `autoupdate` are already filled in, so Scoop's own
excavator keeps it current from then on.

## Publishing a tag by hand

A release calls the workflow after the GitHub release exists. To publish a tag
whose packaging failed, or to backfill one, run it for that tag:

```bash
gh workflow run packaging.yml -f tag=v1.2.30
gh run watch
```

Re-running is safe: the WinGet step skips a version that is already in
`winget-pkgs`, and the Scoop step commits only when the manifest changed. A
Chocolatey re-push of a version that is already queued or approved fails with
`409`.

## Testing a change to a template

The renderer needs nothing but a POSIX shell:

```bash
scripts/render-packaging.sh 1.2.30 <sha256-of-the-zip> /tmp/pkg
```

Then check each channel locally:

```powershell
# WinGet, on Windows with the SDK installed
winget validate /tmp/pkg/winget

# Chocolatey
choco pack /tmp/pkg/chocolatey/bialet.nuspec --output-directory /tmp/out
```

For Scoop, copy `bucket/bialet.json` into a scratch bucket's `bucket/`
directory and run `scoop install bialet` from it.
