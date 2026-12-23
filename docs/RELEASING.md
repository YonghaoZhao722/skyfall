# Releasing Skyfall

Step-by-step for cutting a release. Everything runs on one Mac with the Xcode
27 command line tools; no CI credentials are needed for a local release.

```
config/app.env          single source of truth: bundle id, version, build,
                        minimum macOS, codesign identity, runtime pins
config/runtime.lock     SHA-256 of the bundled runtime dylibs
config/models.lock      SHA-256 + URL of the model onboarding downloads
```

## 0. Prerequisites

- Xcode 27 command line tools (`swift build`, `codesign`, `hdiutil`,
  `notarytool`, `stapler`).
- `python3` (12+) on PATH - `scripts/fetch_runtime.sh` uses it to resolve the
  pinned wheels from PyPI.
- A **Developer ID Application** identity in the keychain, or accept the
  ad-hoc fallback for local verification builds (Gatekeeper will reject
  ad-hoc builds until they are signed and notarized properly). For local
  development, run `scripts/setup_local_codesign.sh` once to create a
  self-signed "Skyfall Local Development" identity instead: privacy grants
  then survive rebuilds.
- For the notarization step: the owner's Apple ID, team id and an
  app-specific password, stored once as a notarytool keychain profile
  (step 5).

## 1. Fetch the runtime libraries

```sh
scripts/fetch_runtime.sh            # first time: downloads + writes config/runtime.lock
scripts/fetch_runtime.sh --force    # re-download and re-pin
```

Downloads exactly the wheels pinned in `config/app.env`
(`litert-lm-nightly 0.21.0.dev20261217`,
`ai-edge-litert-sdk-apple-coreai-nightly 2.6.0.dev20261218`) plus the
sherpa-onnx 2.0.4 macOS arm64 tarball into `build/runtime/`, extracts the four
dylibs the bundle ships (`liblitert-lm.dylib`,
`libLiteRtDispatch_AppleCoreAI.dylib`, `libsherpa-onnx-c-api.dylib`,
`libonnxruntime.dylib`) and records their SHA-256 in `config/runtime.lock`.
Every later build re-verifies those hashes before embedding.

## 2. Icon (first time or after an icon change)

```sh
scripts/make_icon.sh                # assets/app_icon.svg -> assets/AppIcon.icns
```

Rasterises the SVG tile, fits the body to the 824x824 macOS grid on a
1024x1024 canvas, and writes the inspectable intermediate
`build/icon/AppIcon-1024.png` next to the iconset. Also refreshes
`assets/app_icon.png` and `docs/images/app-icon.png`. Commit `assets/` and
`docs/images/app-icon.png` when the icon changes; `build/` is gitignored.

## 3. Build the app

```sh
scripts/build_app.sh --release      # swift build -c release + assemble + lock verify
```

Produces `build/Skyfall.app`. The script verifies `config/runtime.lock`,
copies the four dylibs into `Contents/Frameworks/`, the icon and
`models.lock` into `Contents/Resources/`, and writes `Info.plist` from
`config/app.env`.

`build_app.sh` also signs the bundle (local builds skip the secure timestamp
so they work offline). Identity order: `SIGN_IDENTITY`, the keychain's first
Developer ID Application identity, the self-signed "Skyfall Local Development"
identity from `scripts/setup_local_codesign.sh`, then ad-hoc. Re-signing in
step 4 replaces this with the release signature.

## 4. Sign

```sh
scripts/sign_app.sh
```

Signs the nested dylibs first, then the app, with `--options runtime
--timestamp` and `config/Skyfall.entitlements`. Identity: `SIGN_IDENTITY`
from `config/app.env`, else the first "Developer ID Application" identity in
the keychain, else ad-hoc (with a notice). Ends with
`codesign --verify --deep --strict --verbose=2` and
`spctl --assess --type execute --verbose=2`; the spctl line is expected to
fail before notarization.

## 5. Store the notary credentials (once, per owner)

```sh
xcrun notarytool store-credentials skyfall-notary \
  --apple-id you@example.com --team-id TEAMID \
  --password <app-specific-password>
```

Or with an App Store Connect API **team** key (Users and Access → Integrations →
App Store Connect API → Team Keys; the Issuer ID is the UUID above the keys list —
individual keys are not accepted by notarytool without an issuer):

```sh
xcrun notarytool store-credentials skyfall-notary \
  --key ~/.appstoreconnect/private_keys/AuthKey_<KEYID>.p8 \
  --key-id <KEYID> --issuer <issuer-uuid>
```

`scripts/notarize.sh` then notarizes and staples the app, rebuilds and signs the
DMG around the stapled app, notarizes and staples the DMG, and checks both with
`spctl` (`--type open --context context:primary-signature` for the DMG,
`--type execute` for the app).

The profile name defaults to `skyfall-notary`; override with the
`NOTARY_PROFILE` environment variable. `scripts/notarize.sh` checks the
profile and prints these instructions when it is missing.

## 6. Notarize and staple

```sh
scripts/notarize.sh --dry-run       # print every command, contact nothing
scripts/notarize.sh                 # submit, wait, staple, re-assess
```

Submits `build/Skyfall-<version>.dmg` with `--wait`, staples the ticket onto
the DMG and re-runs `spctl --assess`.

## 7. DMG

```sh
scripts/make_dmg.sh                 # build/Skyfall-<version>.dmg
```

`hdiutil create -format UDZO` with the app and an Applications symlink.
Sign before, notarize after, so the image carries the signed bundle and the
stapled ticket.

## 8. GitHub release

1. Tag: `git tag -a v<version> -m "Skyfall <version>"` and push.
2. Keep the tag `v<version>` and the file name `Skyfall-<version>.dmg`: installed
   copies find the update by them. A release marked as pre-release is not offered.
   Attach `build/Skyfall-<version>.dmg` (and `shasum -a 256` of it in the
   release notes).
   Releases are immutable: once published, files can't be added or replaced. Create
   the release as a draft, attach the DMG, and publish it last.
   Every published release here must have a version as its tag: the updater reads them
   all, and one it can't parse stops updates for everybody. Model files go to
   `PycKamil/skyfall-models`.
3. Notes: what changed (`CHANGELOG.md`), the model the onboarding downloads
   (Gemma 4 E2B Skyfall, ~3.2 GB on macOS 27+, or Gemma 4 E2B ~2.5 GB on
   experimental macOS 26 Metal GPU, Apache-2.0), macOS 27+ requirement
   (macOS 26 experimental), and the verification commands below.

CI (`release.yml`) runs the same scripts when the signing secrets exist; the
expected secret names are documented in `.github/workflows/release.yml`.

## 9. A new language model, without a new app

Installed apps read a list, `MODEL_FEED_URL` in `config/app.env`, and offer the newest
model that is for them. The list is not signed: whoever can write to the Hugging Face
repository can offer a model to every user. A write token does that without the second
factor, so keep write tokens limited to this repository and delete those not in use.

For each model:

1. Pick the version. The first model was 1.0. The same base model trained further is 1.1,
   1.2 and so on; another base model, or one that needs a new version of the app, is 2.0
   and gets its own Hugging Face repository.
2. Upload the file to the Hugging Face repository over the old one and tag that commit with
   the version (`v1.1`). The tag is for people. In the list, use the URL with the commit
   hash, never `main` or the tag: both can be moved.
3. Write the list (the format is at the top of `scripts/model_feed.swift`). `file` is
   `LITERT_MODEL_FILENAME` of the apps it works with. `secondOpinionThreshold` comes from
   `bench second-opinion` with this model.
4. `scripts/model_feed.swift models.json` checks the list. Upload `models.json` last.
   Apps see it within a day.
5. Point `[model]` in `config/models.lock` at the same file and version, with a new `id`, for
   the next app release: until then new users download the old model and are offered this one.

To take 1.1 back, offer the file of 1.0 as 1.2: versions only go up. When the app's prompts
change so that older models or apps no longer fit, change `LITERT_MODEL_FILENAME`.

## Verifying a downloaded build

```sh
shasum -a 256 Skyfall-0.1.0.dmg                 # against the release notes
spctl --assess --type execute -v /path/Skyfall.app
codesign --verify --deep --strict --verbose=2 /path/Skyfall.app
codesign -dv --entitlements - /path/Skyfall.app # hardened runtime + entitlements
xcrun stapler validate Skyfall-0.1.0.dmg        # notarization ticket present
```

`spctl` accepted + `stapler validate` OK means the bundle is Developer ID
signed and carries a notarization ticket.