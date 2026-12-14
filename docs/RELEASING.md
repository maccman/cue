# Releasing Cue

This guide covers building release artifacts locally, configuring Apple Developer ID code signing and notarization in GitHub Actions, cutting a release tag, and how Cue's built-in auto-updater verifies downloads.

## Quick Start: Cutting a Release

1. Ensure `main` is green in CI (`.github/workflows/ci.yml`) and ready to ship.
2. Create and push an annotated or lightweight semver tag starting with `v`:

   ```bash
   git tag v1.0.0
   git push origin v1.0.0
   ```

3. GitHub Actions (`.github/workflows/release.yml`) runs on `macos-26` and automatically:
   - Derives `VERSION` from the tag (`v1.0.0` → `1.0.0`) and `BUILD_NUMBER` from `github.run_number`.
   - Runs `swift test -Xswiftc -warnings-as-errors`.
   - Builds `Cue.app`, injects `CFBundleShortVersionString` and `CFBundleVersion` without mutating `Resources/Info.plist`, and signs with Developer ID + Hardened Runtime (or ad-hoc `-` if signing secrets are not configured).
   - Packages `Cue-<version>-macOS.zip`, `Cue-<version>-macOS.dmg` (with an `/Applications` drag-install symlink), and `SHA256SUMS.txt`.
   - If notarization secrets are configured, notarizes and staples both `Cue.app` (re-zipped into `Cue-<version>-macOS.zip`) and `Cue-<version>-macOS.dmg`, then regenerates `SHA256SUMS.txt` from the final stapled artifacts.
   - Publishes a GitHub Release on `maccman/cue` with generated release notes and all three assets attached. Tags containing `-` (for example `v1.1.0-beta.1`) are automatically marked as prereleases.

You can also re-run or publish an existing tag manually via **Actions → Release → Run workflow** (`workflow_dispatch`) by providing the `tag` input.

---

## Configuring Apple Developer ID Signing & Notarization

Without signing secrets, the release workflow still succeeds and publishes ad-hoc signed builds. For Gatekeeper-clean installs and seamless in-app auto-updates, configure Apple Developer ID signing and notarization secrets on GitHub Actions.

### Guided Setup (Recommended)

Run the interactive helper on a Mac that has your **Developer ID Application** certificate installed in Keychain Access:

```bash
./scripts/setup-github-signing.sh
```

The script lists available `Developer ID Application` identities, exports a temporary `.p12` outside the repository (zeroed and deleted on exit), and uploads the secrets directly via `gh secret set`. No secrets are ever written into the repository.

### Manual GitHub Actions Secrets Reference

Configure these under **Settings → Secrets and variables → Actions** in `maccman/cue`:

#### 1. Code Signing (Required for Developer ID)

| Secret | Description |
| --- | --- |
| `APPLE_CERTIFICATE_P12_BASE64` | Base64-encoded `.p12` containing your **Developer ID Application** certificate and private key (`base64 -i cert.p12 \| tr -d '\n'`). |
| `APPLE_CERTIFICATE_PASSWORD` | Passphrase used when exporting the `.p12` archive. |
| `APPLE_SIGNING_IDENTITY` | Exact certificate common name, e.g. `Developer ID Application: Example Studio (TEAMID1234)`. |

#### 2. Apple Notarization (Choose One Option)

**Option A — App Store Connect API Key (Recommended)**

| Secret | Description |
| --- | --- |
| `ASC_KEY_ID` | App Store Connect API Key ID (10 characters). |
| `ASC_ISSUER_ID` | App Store Connect Issuer ID (UUID). |
| `ASC_PRIVATE_KEY_BASE64` | Base64-encoded contents of `AuthKey_<KEY_ID>.p8`. |

**Option B — Apple ID + App-Specific Password**

| Secret | Description |
| --- | --- |
| `APPLE_ID` | Apple Developer account email address. |
| `APPLE_TEAM_ID` | 10-character Apple Developer Team ID. |
| `APPLE_APP_SPECIFIC_PASSWORD` | App-specific password generated at `appleid.apple.com`. |

If both Option A and Option B are configured, the workflow prefers Option A (App Store Connect API Key). The ephemeral runner keychain (`build.keychain-db`) and decoded key files are always deleted in an `if: always()` cleanup step.

---

## Local Release Packaging

To test the exact packaging pipeline locally:

```bash
# Ad-hoc signed release bundle + ZIP + DMG + SHA256SUMS.txt
./scripts/build-app.sh release --version 1.0.0 --build-number 1 --zip --dmg --checksums

# Developer ID signed local build (enables Hardened Runtime + timestamp automatically)
SIGN_IDENTITY="Developer ID Application: Example Studio (TEAMID1234)" \
  ./scripts/build-app.sh release --version 1.0.0 --zip --dmg --checksums
```

To regenerate the app icon after editing `scripts/generate-app-icon.swift`:

```bash
swift scripts/generate-app-icon.swift --icns-out Resources/AppIcon.icns
```

---

## How Cue's Auto-Updater Verifies Releases

Cue includes a native GitHub Releases updater (`ReleaseUpdater`) targeting `maccman/cue`. Before installing any update, it enforces the following verification chain:

1. **Release selection**: Queries `/repos/maccman/cue/releases/latest`, ignoring drafts and prereleases, and locates the `Cue-<version>-macOS.zip` archive and `SHA256SUMS.txt`.
2. **Trusted host validation**: Only downloads over `https://` from trusted GitHub asset hosts (`github.com`, `objects.githubusercontent.com`, `release-assets.githubusercontent.com`, `codeload.github.com`).
3. **SHA-256 integrity check**: Computes the downloaded archive's SHA-256 digest via `CryptoKit` and requires an exact match against the relative filename entry in `SHA256SUMS.txt` before extracting.
4. **Code signature verification**: Extracts into a temporary directory via `ditto -x -k` and runs `codesign --verify --deep --strict` on the staged `Cue.app`.
5. **Team ID continuity**: Inspects `codesign -dv` on the currently running `Cue.app`. If the installed app carries a Developer ID `TeamIdentifier`, the downloaded update must carry the exact same `TeamIdentifier`, preventing signing-identity downgrade or substitution attacks.
6. **Atomic swap with rollback**: Terminates managed helper processes, waits for the current PID to exit, atomically swaps the `.app` bundle (rolling back to a backup copy if replacement fails), and relaunches Cue.

## Signing Daybreak

The separate **Sign Daybreak** workflow can only be dispatched on the default branch by the repository owner. It accepts a proposed version tag and the full commit SHA at the tip of the owner's Daybreak main branch. It verifies the repository ID and passing CI before building without secrets. A fresh Mac runs only Cue's signing script, validates the app and signs and notarizes it using the existing Apple credentials.

This workflow has read-only repository permissions. It returns a ZIP and DMG as a workflow artifact for 14 days. It cannot publish either product. Daybreak's release command handles the transfer and publication. Cue's own release workflow is independent. When rotating Daybreak's public Sparkle key or changing the bundled framework layout, review the checks in `scripts/sign-daybreak.sh`.
