# Releasing ProcKeep

## Prerequisites

- Confirm `make check` passes cleanly on Apple Silicon (`arm64`) with zero warnings.
- Update `VERSION` in `Makefile`, `AppIdentity.version` in `Sources/ProcKeepCore`, and `CHANGELOG.md` (move entries from `[Unreleased]` to the dated release section).
- Verify `LICENSE` (`MITNC-1.0`) and bilingual READMEs pass the repository audit.

## Release process

1. Commit the version update on `main` and push `main` to GitHub.
2. Create and push an annotated tag matching `Makefile` `VERSION` (for example, `v0.0.1`).
3. Build, test, verify, and package locally on Apple Silicon:

```sh
make dist SIGN_IDENTITY="-" SKIP_SIZE_CHECK=1
```

4. Publish the GitHub Release with `dist/ProcKeep-<version>-arm64.zip` and `dist/ProcKeep-<version>-arm64.zip.sha256`:

```sh
gh release create v<version> dist/ProcKeep-<version>-arm64.zip dist/ProcKeep-<version>-arm64.zip.sha256 --title "ProcKeep v<version>"
```

5. Update `iuhgnauh/homebrew-tap` using `./scripts/update-cask.sh prockeep <version> <sha256>`.

## Post-release verification

- Download the published `ProcKeep-<version>-arm64.zip` from GitHub Releases and verify its SHA256 matches the attached `.sha256` file and `homebrew-tap/Casks/prockeep.rb`.
- Install via `brew tap iuhgnauh/tap && brew trust iuhgnauh/tap && brew install --cask iuhgnauh/tap/prockeep` on a clean environment and confirm `ProcKeep.app` launches, `prockeep status --json` succeeds, and `codesign --verify --deep --strict /Applications/ProcKeep.app` passes.
