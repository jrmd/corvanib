# Releasing Corvanib

Corvanib uses Sparkle 2 and the `murmur-releases` R2 bucket (kept under its original internal name so historical release archives stay intact). The public feed is https://updates.corvanib.com/appcast.xml, with `updates.murmur.bonusobjective.com` redirecting to it so existing Murmur installs upgrade seamlessly.

## Release checklist (stable)

1. **Be on `main`.** `Packaging/release.sh` refuses to build a stable release from any other branch.
2. **Bump the version.** Set `CFBundleShortVersionString` (e.g. `0.13.0`) and increment the numeric `CFBundleVersion` in `project/Info.plist`. Build numbers must strictly increase across both channels (`release.sh` checks the live appcast).
3. **Run the tests.** `swift test`. Optionally `CORVANIB_LIVE=1 swift test --filter TidyLiveTests` if clean-up models changed.
4. **Build and notarize.** `Packaging/release.sh`. It archives, signs, notarizes, staples, zips and writes a signed appcast under `build/releases/<version>-<build>/feed`. Nothing is uploaded yet.
5. **Inspect the feed.** Check `feed/appcast.xml` has the new `<sparkle:version>`, no `<sparkle:channel>`, the right download URL and a signature, and that the zip opens to a signed, stapled `Corvanib.app` (`codesign --verify --deep --strict` and `spctl -a -vv`).
6. **Test the update.** On a clean Mac with the previous version installed, point it at the new feed and let Sparkle update. Confirm the app relaunches, keeps its permissions, and dictates.
7. **Publish.** `Packaging/release.sh --publish` uploads the versioned archive, then `Corvanib-latest.zip` (plus `Murmur-latest.zip` for legacy links), then the feed. The script refuses to overwrite an existing archive.

## Experimental channel

Experimental builds live on the long-lived `experimental` git branch and ship through the same `appcast.xml` tagged with `<sparkle:channel>experimental</sparkle:channel>`. Users on the default **Stable** channel never see them; users who switch **Settings › About › Update channel** to **Experimental** receive both experimental and stable updates (whichever has the higher `CFBundleVersion`).

### Shipping an experimental build

1. **Be on `experimental`.** `Packaging/release.sh --channel experimental` refuses to run from `main` or any other branch.
2. **Bump the version.** Use an `-exp.<n>` pre-release marketing version (e.g. `0.13.0-exp.1`) and increment `CFBundleVersion` above the highest build currently in `appcast.xml`.
3. **Build and notarize.** `Packaging/release.sh --channel experimental`. Confirm the new item in `feed/appcast.xml` carries `<sparkle:channel>experimental</sparkle:channel>`.
4. **Publish.** `Packaging/release.sh --channel experimental --publish`. This uploads the versioned zip, `Corvanib-experimental-latest.zip`, and `appcast.xml`, leaving `Corvanib-latest.zip` and `Murmur-latest.zip` untouched for stable users.

### Bringing branches together

- **Promoting experimental to stable:** merge `experimental` into `main`, set `CFBundleShortVersionString` to the stable version (e.g. `0.13.0`, dropping `-exp.<n>`), bump `CFBundleVersion` higher than the latest experimental build, and release from `main`. Anyone on the Experimental channel automatically picks up the stable build too, and switching back to Stable keeps them on it.
- **Syncing `main` hotfixes into `experimental`:** after shipping a stable hotfix on `main`, merge `main` back into `experimental` so the next experimental build includes the fix and gets the next higher `CFBundleVersion`.

## Signing and credentials

The Sparkle signing key is stored in the macOS login Keychain under the `murmur` account name (kept from before the rename to Corvanib so existing installs can still verify updates). Back it up securely outside this machine: use `generate_keys --account murmur -x <secure-path>` from `build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin`, then move the file to an encrypted backup and remove the local export. Never commit or share it. Losing this key can prevent existing users from updating.

The Developer ID Application identity for team DQG6RVCCWV and a `notarytool` Keychain profile named `murmur` are required. Configure the profile using `xcrun notarytool store-credentials murmur`; enter credentials in its prompts. Wrangler must be logged in to the Cloudflare account containing the bucket.

`Packaging/release.sh` reads `DEVELOPMENT_TEAM`, `DEVELOPER_ID`, `NOTARY_PROFILE`, `SPARKLE_ACCOUNT`, `R2_BUCKET` and `RELEASE_BASE_URL` from the environment and defaults to the official values, so a fork can release its own build without editing the script.

## Caching

The feed and `Corvanib-latest.zip` are uploaded with `no-cache, max-age=0, must-revalidate`; versioned archives are uploaded `immutable` with a one-year lifetime. Cloudflare's default Browser Cache TTL (four hours) overrides those origin headers for `.zip` responses, so the website's download link can serve a stale build for hours after a release. Fix it in one of two ways:

- **Point the download at the versioned URL.** The release script prints it (`Versioned archive: https://updates.corvanib.com/Corvanib-<version>-<build>.zip`). Serving that from the website is safe to cache forever and is the simplest fix; `Corvanib-latest.zip` then only exists for links that cannot be updated.
- **Or make Cloudflare respect the origin.** In the Cloudflare dashboard for the zone, set Caching → Configuration → Browser Cache TTL to *Respect Existing Headers*, or add a Cache Rule matching `http.request.uri.path eq "/Corvanib-latest.zip"` with Edge TTL and Browser TTL both set to *Respect origin cache-control*. Purge that URL after publishing if a stale copy is already cached.

## Notes

Each run retains its output under `build/releases/`. Keep historical archives available: existing feed entries may refer to them. Do not publish two releases concurrently. For subsequent releases, the script retrieves and preserves the current feed; it deliberately does not create delta updates.
