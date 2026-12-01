# Developing Cohort

## Layout

| Path | What |
|---|---|
| `Sources/HermesKit` | Hermes clients behind `HermesTransport`: `GatewayClient` (sign-in, WebSocket) and `HermesClient` (API key, SSE); models, errors, session classifier |
| `Sources/CohortUI` | SwiftUI views and app state (shared by the app and the snapshot tool) |
| `Sources/Cohort` | `@main` app and the Sparkle updater |
| `Sources/CohortProbe` | `cohort-probe`: test HermesKit against a server from the terminal |
| `Sources/CohortSnapshot` | `cohort-snapshot`: render real UI states to PNGs without showing a window |
| `Tests/HermesKitTests` | Parsing, errors and requests |
| `Tests/CohortUITests` | App state against the mock servers, which the tests start themselves (needs `python3`) |
| `Scripts/mock_hermes_server.py` | Mock API server (profiles, cron sessions, SSE, image parts, `--legacy`). `POST /_mock/set` makes it fail on purpose: see `CFG` in the script |
| `Scripts/mock_hermes_gateway.py` | Mock gateway, both kinds (`--dialect standalone\|webapp`), sign-in `admin` / `mock-password` |
| `Scripts/build-app.sh` | Build `build/Cohort.app` (version stamping, universal builds, Sparkle, signing) |
| `Scripts/build-number.sh`, `Scripts/test-build-number.sh` | Build number for a version, and its tests |
| `Scripts/package-release.sh`, `Scripts/appcast.py` | Zip, DMG, checksums and the signed Sparkle appcast for a release |
| `Scripts/release.sh` | Bump the version, tag and push: CI does the rest |
| `Scripts/frame-screenshot.swift` | Put a window screenshot on a backdrop for the README |
| `install.sh` | The `curl … \| bash` installer |
| `.github/workflows/release.yml` | Builds and publishes a release for every `v*` tag |

## Build & run

```sh
Scripts/build-app.sh            # → build/Cohort.app (ad-hoc signed, sandboxed)
open build/Cohort.app
```

`VERSION=0.2.0` stamps a version (the build number is derived so Sparkle's ordering follows the tags: 0.2.0
→ 200099, and pre-releases below it: alpha N → 2000NN, beta N → 30+N, rc N → 60+N, N up to 29), `UNIVERSAL=1` builds for Apple silicon and Intel, and `Scripts/build-app.sh debug`
makes a debug build. Debug builds never check for updates.

API keys: builds signed by an Apple developer team (`CODESIGN_IDENTITY=… Scripts/build-app.sh`) keep them in
the login keychain. Local ad-hoc builds can't: the keychain trusts an app by a hash of its exact build, so
every rebuild asked for your login password. Those builds store keys in `credentials.json` in Cohort's
sandbox container instead (mode 0600, excluded from backups; macOS asks before another app reads a
container). Keys saved in the keychain by older builds move over the first time they can be read without a
prompt.

Building needs Swift 6.2 and the macOS 26 SDK. With only the Command Line Tools, the macOS 27 SDK fails
(`SwiftUIMacros` plugin not found), so point `SDKROOT` at 26.5. Tests also need the Testing framework on the
search path, and `python3` for the mock server:

```sh
export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
F=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
L=/Library/Developer/CommandLineTools/Library/Developer/usr/lib
swift test --disable-keychain -Xswiftc -F$F -Xlinker -F$F -Xlinker -rpath -Xlinker $F -Xlinker -rpath -Xlinker $L
```

## Headless verification

```sh
python3 Scripts/mock_hermes_server.py --port 18642 &           # full API
python3 Scripts/mock_hermes_server.py --port 18643 --legacy &  # old build, chat-only
swift run cohort-probe --sessions --jobs                       # uses .env (HERMES_API_ENDPOINT / HERMES_API_KEY)
swift run cohort-snapshot --out /tmp/shots --mock http://127.0.0.1:18642 --legacy http://127.0.0.1:18643 --env .env
```

Gateway:

```sh
python3 Scripts/mock_hermes_gateway.py --port 18650 --dialect webapp &
swift run cohort-probe --gateway https://my-server.example --username-file U --password-file P          # reads only
swift run cohort-probe --gateway https://my-server.example --username-file U --password-file P --write  # adds and deletes its own "Cohort test" chats
swift run cohort-snapshot --out /tmp/shots --gateway http://127.0.0.1:18650
```

`--lab` adds checks that change bots and routines and need a scripted model. Use it only on a throwaway
server. So too the app-level gateway tests, which run against the mocks unless `COHORT_GATEWAY_URL`,
`COHORT_GATEWAY_USERNAME_FILE` and `COHORT_GATEWAY_PASSWORD_FILE` name a throwaway gateway
(`COHORT_GATEWAY_RESTART`, a command that restarts it, adds the restart test).

`.env` keys: `HERMES_API_ENDPOINT`, `HERMES_API_KEY`, optional `HERMES_PROFILE`, and `HERMES_KEY_<PROFILE>` for
extra multiplexed profiles (each profile needs its own key).

The snapshot tool orders its windows in *below the desktop wallpaper* and captures them with ScreenCaptureKit,
so nothing appears on screen (it needs Screen Recording permission for your terminal).

## Releasing

```sh
Scripts/release.sh 0.2.0
```

That bumps `Resources/Info.plist`, commits, tags `v0.2.0` and pushes. Publishing a release with a new
`v…` tag on github.com works too, and keeps the notes you wrote there. Either way the
[Release workflow](../.github/workflows/release.yml) then:

1. runs the tests and builds a universal, ad-hoc signed `Cohort.app` with the tag's version;
2. packages `Cohort.zip`, `Cohort.dmg` and `SHA256SUMS.txt`;
3. signs the zip with Sparkle's EdDSA key and writes `appcast.xml`, pointing at this release's zip;
4. creates the release as a draft, uploads the files, then publishes it, so
   `releases/latest/download/…` never points at a release that's missing them.

If a run fails part-way, run it again: it only skips a release that's published with all four files, and it
replaces files and publishes a draft an earlier run left behind.

Tags with a suffix (`v0.3.0-beta.1`) become pre-releases, which `releases/latest` and so installed
copies skip. Someone who installed a beta by hand is offered the final, because its build number is higher.

### Updates

Installed copies use [Sparkle](https://sparkle-project.org). `SUFeedURL` is
`https://github.com/j4ckxyz/cohort/releases/latest/download/appcast.xml`, so the newest release is always
the feed and nothing gets committed back to the repo. Sparkle checks once a day (and from
*Cohort ▸ Check for Updates…*), verifies the zip against `SUPublicEDKey`, and installs it through its
installer XPC service, which a sandboxed app needs (`SUEnableInstallerLauncherService` and the
`app.cohort.mac-spks` / `-spki` mach-lookup entitlements).

Builds are ad-hoc signed, not notarized: there's no Apple Developer ID. Sparkle treats ad-hoc
signatures like unsigned ones and relies on the EdDSA signature. To ship with a Developer ID later, set
`CODESIGN_IDENTITY` in the workflow and add a notarization step.

### The signing key

The workflow needs the `SPARKLE_PRIVATE_KEY` repository secret. The key lives in your login keychain under
the account `cohort`; Sparkle's tools are in the
[Sparkle release](https://github.com/sparkle-project/Sparkle/releases) archive (`bin/`):

```sh
bin/generate_keys --account cohort -p                   # print the public key (SUPublicEDKey)
bin/generate_keys --account cohort -x key.txt           # export the private key…
gh secret set SPARKLE_PRIVATE_KEY < key.txt && rm key.txt  # …into the repository secret
```

Keep a backup of the private key (a password manager is fine). Losing it means installed copies can't
verify new updates, and everyone would need to reinstall with `install.sh`.

To package a release locally (without publishing), after building with a `VERSION`:

```sh
TAG=v0.2.0 SPARKLE_BIN=/path/to/Sparkle/bin Scripts/package-release.sh notes.md
```

