# Security Policy

## Supported Versions

Security updates are provided for the latest release in the current minor series:

| Version | Supported | Platform Requirement |
| --- | --- | --- |
| Latest minor release | Yes | macOS 15.0 Sequoia or later (`arm64` / `x86_64`) |
| Older releases | No | — |

## Security & Privacy Architecture

CCX is designed with a minimal attack surface and local-first privacy:

- **100% Native Apple Frameworks**: Built exclusively with Swift 6 and system Apple frameworks (AppKit, SwiftUI, ScreenCaptureKit, Metal/CoreImage, AVFoundation/VideoToolbox, Apple Vision, Compression, CryptoKit, and Security) with **zero third-party runtime dependencies**.
- **Local-Only Captures, OCR & Recordings**: Screenshots, on-device Vision OCR, and screen recordings stay entirely on your Mac. CCX collects **zero analytics, crash reports, or telemetry** and never uploads user content.
- **File-Descriptor-Anchored Private Storage (`PrivateFileSecurity`)**: All private directories and files (recent snip history in `~/Library/Caches/com.lizhichaox.ccx/RecentSnips`, temporary recordings, per-session `AVAssetWriter` staging subdirectories, and `CCXPasteboard` caches) are guarded via `PrivateFileSecurity` (and matching `O_NOFOLLOW` / `O_CLOEXEC` opens across `RecordingFileSecurity`, `AtomicFileWriter`, and `ClipboardImageCodec`) using open directory descriptors (`O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`), `openat`, `fstat` / `fstatat(AT_SYMLINK_NOFOLLOW)`, `fchmod` (`0700` directories, `0600` files with permission self-healing on open descriptors), `st_nlink == 1` hard-link guards, `unlinkat`, and `renameat` atomic file replacement.
- **Zero-Residue Recording Spool & Privacy Policies**:
  - Streaming `GIF89a` capture opens a `0600` spool file, immediately enables `F_NOCACHE`, and unlinks its directory entry via `unlinkat` while retaining only the open file descriptor (zero page-cache pollution, zero lingering path, automatic kernel reclamation on crash).
  - The `Clear on Quit` (`clearOnQuit`) retention policy operates strictly in memory (zero `RecentSnips` disk writes, purging prior on-disk cache immediately on activation, cleaning temporary pasteboard caches and any CCX-owned pasteboard item on quit without touching third-party clipboard data, and purging temporary pasteboard caches when switching to `Don't Save`), while `Clear After 24h` (`clearAfter24Hours`) expires aged snip history and temporary `$TMPDIR/CCXPasteboard` recordings automatically via a background timer.
  - **Private Clipboard** marks copied items (text, images, and every URL in multi-file copies) with both `org.nspasteboard.TransientType` and `org.nspasteboard.ConcealedType`. CCX also respects third-party `org.nspasteboard.ConcealedType` and `org.nspasteboard.TransientType` markers (such as password managers), never reading, previewing, or pinning concealed or transient clipboard entries written by other apps. Clearing snip history clears the system pasteboard only if CCX still owns the current `changeCount`, never erasing third-party clipboard data.
  - `PermissionManager.resetTCCPermission(_:)` is scoped strictly to `Bundle.main.bundleIdentifier` and executes `/usr/bin/tccutil` with a minimal sanitized environment (`PATH=/usr/bin:/bin:/usr/sbin:/sbin`, `LC_ALL=C`); `AppRelauncher` likewise launches `/bin/sh` with the same sanitized environment and positional arguments only (`$1`, `$2`).
- **Cryptographically Verified In-App Updates**: Background update checks are **check-only by default** (fetching only release metadata without downloading archives or restarting automatically) and can be disabled anytime in **Settings → Updates**; automatic background download and idle/quit installation is strictly opt-in (`automaticallyInstallsUpdates`, default `false`), and any uninstalled staging directories in `$TMPDIR/CCXUpdates` are removed on quit. Update checks connect only over HTTPS to an allowlisted set of GitHub Releases hosts and CCX repository release paths (with redirect-loop caps, header stripping across redirects, `api.github.com` redirects restricted to `/repos/lizhichaox/ccx/` and blocked on asset/manifest fetches, anti-downgrade version enforcement, and fail-closed startup disabling if `CFBundleShortVersionString` is unparseable). Every update undergoes:
  - Optional fail-closed offline Ed25519 manifest verification (`SHA256SUMS.txt.sig` verified via `CryptoKit.Curve25519.Signing.PublicKey` over `SHA256SUMS.txt` bytes prior to downloading or extracting `.zip`, configured at build time via `Info.plist` `CCXManifestSigningPublicKey` / `$(CCX_MANIFEST_SIGNING_PUBLIC_KEY)`), followed by streaming SHA-256 verification against conflict-free `SHA256SUMS.txt` manifests
  - Pre-extraction ZIP validation (`AppUpdateArchiveValidator`): strict extra-field allowlist (permitting only standard Unix/timestamp fields emitted by `ditto` while rejecting `0x0001` ZIP64, `0x7075` Info-ZIP Unicode Path, and unknown fields), sorted disjoint Local File Header spans with zero unvalidated slack bytes (`cdEndOffset == foundEOCDOffset`), APFS NFC/NFD and case-insensitive duplicate path shadowing checks, path traversal / symlink / special-file / setuid checks, and bounded 64 KB streaming DEFLATE inflation verification via Apple's `Compression` framework (`COMPRESSION_ZLIB`) before bounded-timeout `/usr/bin/ditto` extraction with a sanitized environment
  - Apple `Security` framework code-signature verification (`SecStaticCodeCheckValidity`): Developer ID certificate chain, matching Bundle ID (preferring the running app's signed identity) and Team ID, Hardened Runtime, strict entitlements allowlist (`com.apple.security.device.audio-input` and `com.apple.security.app-sandbox = false` only, rejecting `get-task-allow`, `disable-library-validation`, `allow-dyld-environment-variables`, `allow-unsigned-executable-memory`, `allow-jit`, and any unexpected key), trusted secure timestamp (`kSecCodeInfoTimestamp`), certificate revocation checks (`kSecCSEnforceRevocationChecks` — failing closed on explicit revocation while tolerating unreachable offline probes), and Apple Notarization validation (`notarized` requirement)
  - `/Applications` TOCTOU mitigation: fresh signature re-verification immediately before quit-time staging, followed by a detached `/bin/sh` swap helper launched with a sanitized minimal environment and positional arguments only (`$1`–`$7`, zero shell interpolation) that waits for process exit and enforces staged bundle ownership (`[ -O "$staged" ]`) and `/usr/bin/codesign --verify --deep --strict -R "=$req" -- "$staged"` (matching Developer ID, Bundle ID, Team ID, expected `CFBundleShortVersionString`, and excluding debug/Hardened-Runtime escape entitlements) before rollback-safe atomic replacement and relaunch

## Local Development & Release Guardrails

- Enable the repository's built-in `pre-commit` and `pre-push` secret/local-config checks once per clone with `git config core.hooksPath .githooks`. These hooks run `scripts/check-secrets.sh` to block local env/signing files, credential file extensions (`.p8`, `.p12`, `.pfx`, `.pem`, `.key`, `.cer`, `.crt`, `.der`, `.asc`, `.gpg`, `.mobileprovision`, `.jks`, `.keystore`), hardcoded credentials or local home paths, and exact values from untracked `.env` or `Config/LocalSigning.xcconfig` files from being committed or pushed. Run `./scripts/check-secrets.sh --all` anytime to audit all tracked files.
- `scripts/package-release.sh` fails closed when `.env`, App Store Connect `.p8` keys, or optional Ed25519 manifest signing keys (`--sign-manifest-key` / `CCX_MANIFEST_SIGNING_KEY`) are symlinks or have permissions wider than `600`/`400`, verifies that the Ed25519 signing key's derived public key matches `CCXManifestSigningPublicKey` in the built `Info.plist` when embedded, anchors `"Developer ID Application:"` certificate lookups, re-runs `codesign --verify --deep --strict` after notarization stapling, and fails closed on `spctl` Gatekeeper assessment whenever notarization is enabled.

## Reporting a Vulnerability

If you discover a security vulnerability in CCX, **please do not open a public GitHub issue**.

Instead, please disclose it privately through GitHub Security Advisories:

- **GitHub Security Advisories**: https://github.com/lizhichaox/ccx/security/advisories/new

Please include as much detail as possible to help reproduce and assess the report (affected CCX version, macOS version, reproduction steps, and potential impact). Reports will be acknowledged promptly and addressed in an upcoming patch release.
