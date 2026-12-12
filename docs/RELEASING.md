# Releasing Wink

`scripts/release.sh` turns a clean checkout into a downloadable `Wink-<version>.dmg`:

1. Builds a fresh release copy (`build-release/`) with the real Keychain for cookie encryption. Dev builds use Chromium's mock keychain.
2. Signs it inside-out with a Developer ID: hardened runtime, secure timestamp, and per-process entitlements from `Resources/Entitlements/`. Chromium's renderer and GPU helpers JIT-compile code. The browser and its utility helpers need camera, microphone, location and Bluetooth access so macOS can show its permission prompts for websites.
3. Checks that every Mach-O inside is signed with that identity, timestamped, and (for executables) hardened.
4. Notarizes the app with Apple and staples the ticket.
5. Packs the DMG, then signs, notarizes and staples it.
6. Runs a Gatekeeper assessment and writes a SHA-256 next to the DMG.

## One-time setup

- **Certificate.** Install the "Developer ID Application" certificate in the login keychain (`security find-identity -v -p codesigning` lists it).
- **Notary credentials.** Save them once, so no password is ever on a command line. This prompts for an app-specific password from appleid.apple.com:

  ```sh
  xcrun notarytool store-credentials wink-notary --apple-id <Apple ID> --team-id <TEAMID>
  ```

- **Agreements.** The team's agreements at developer.apple.com must be current. Otherwise notarytool fails with *"A required agreement is missing or has expired"*.

## Build a release

```sh
WINK_SIGN_IDENTITY="Developer ID Application: <Name> (<TEAMID>)" scripts/release.sh
```

The DMG and its `.sha256` land in `build-release/dist/`.

- `WINK_NOTARY_PROFILE` selects another credentials profile (default `wink-notary`).
- `WINK_SKIP_NOTARIZE=1` signs without notarizing, for a quick local check.

The version comes from `project(Wink VERSION …)` in `CMakeLists.txt`.

## Publish

Releases are public downloads on [wink-browser/releases](https://github.com/wink-browser/releases), which holds no source. Attach the DMG as `Wink.dmg`, so the website's link to the latest release keeps working:

```sh
v=0.2.0
cp build-release/dist/Wink-$v.dmg Wink.dmg && shasum -a 256 Wink.dmg > Wink.dmg.sha256
gh release create v$v --repo wink-browser/releases --title "Wink $v" --notes-file notes.md Wink.dmg Wink.dmg.sha256
```

Then tell installed copies about it. The website ([wink.minnebo.ai](https://wink.minnebo.ai), repository `wink-browser/website`, hosted on Vercel) serves both update checks from `latest.json`:

- `/api/appcast` is the Sparkle feed of Wink 0.4 and later. It offers a release only when `latest.json` has its `sparkle` fields. Copy them from `build-release/dist/Wink-<version>.update.json`, which `release.sh` writes after signing the DMG. Add `notesHTML`, the short notes Sparkle shows.
- `/api/ping` serves 0.3 and earlier, which tell the user and link to the download.

Bump `version` and `notes`, replace `sparkle`, commit, and deploy with `vercel deploy --prod`. The Download button needs no change: it always points at `releases/latest/download/Wink.dmg`. The feed must name the version's own URL (`releases/download/v<version>/Wink.dmg`), because its signature covers exactly that file.

## The Claude plugin

The plugin in `plugin/` (`wink-browser`) has its own version, in `plugin/.claude-plugin/plugin.json` and again as `$VERSION` in `plugin/scripts/wink-mcp.pl` (a test keeps the two equal). People get it from two places, and both read this repository:

- **This repository as a marketplace** (`.claude-plugin/marketplace.json`): `/plugin install wink-browser --marketplace wink-browser/wink` installs what is on `main`. Claude Code offers an update when the version changes, so raise it with every change to `plugin/`.
- **Anthropic's plugin directory**, managed at [claude.ai/directory/manage](https://claude.ai/directory/manage). It follows the branch or tag given when the plugin was submitted, scans each new commit there, and a new version goes live once it passes (a reviewer reads versions that are held). The listing's icon is fixed by the first submission.

Before pushing a change to the plugin:

```sh
claude plugin validate ./plugin --profile directory --strict   # what the directory checks, as far as the CLI knows
claude plugin validate . --strict                              # the marketplace file
python3 -I Tests/plugin_test.py build/Wink.app                 # the launcher, with stand-ins and with a real Wink
```

The launcher and the installer pin Wink's Developer ID team (`PVCW4PP6LW`). If releases are ever signed by another team, ship a plugin that accepts both teams before the first such release.

After each Wink release, run the plugin's installer once on a Mac without Wink (`sh plugin/skills/setup/scripts/install-wink.sh`): it downloads the new `Wink.dmg` from the public link and checks it the way a new user's Mac will. If the DMG's size changed a lot, correct the "about 110 MB" it prints.

## The update signing key

Sparkle verifies every update with the EdDSA public key in `Resources/Info.plist.in` (`SUPublicEDKey`). `release.sh` signs with the private key in the login Keychain item **Wink update signing key** (account `wink-sparkle`), which `security` reads without a prompt. Sparkle's own copy is under account `wink-browser`. Keep a backup somewhere safe, such as a password manager:

```sh
third_party/sparkle/bin/generate_keys --account wink-browser -x ~/Desktop/wink-update-key   # then store it and delete the file
```

The key was replaced in 0.9.0, after the first one was lost with an old Mac. Sparkle lets a Developer ID–signed app take an update signed with a new key, as long as the app and its disk image are signed by the same team (its "key rotation"); an app or disk image from another team as well as a new key would be refused, so never change both at once. Keep a copy of the key somewhere safe, apart from this Mac.

## Updating the engine

`engine.lock` pins CEF. On Apple silicon it is a build with proprietary codecs (see [Architecture](ARCHITECTURE.md#why-cef--a-native-shell)), so a new CEF version takes three steps:

1. Get a codecs build of exactly that version from a source you've vetted: a run of a public build workflow whose script you've read, or your own build.
2. Check it against the official distribution of the same version. `include/` and `libcef_dll/` must match apart from formatting, and so must the `Release/` file list.
3. Mirror it as a release of this repository, then update `CEF_VERSION`, `CHROMIUM_VERSION`, `ENGINE_RELEASE` and `CEF_SHA256_MACOSARM64` together:

   ```sh
   gh release create engine-<version>-codecs --repo wink-browser/wink --latest=false cef_binary_*.tar.bz2 cef_binary_*.tar.bz2.sha256
   ```

`make bootstrap` then fetches it with `gh` and verifies the SHA-256.

## Before shipping

- **Launch the signed app.** Hardened-runtime problems show up as helper processes failing to start: blank pages or a crashed renderer.
- **First launch changes cookie encryption.** A release build encrypts cookies with the real Keychain item ("Wink Safe Storage"), not the dev mock keychain, so the first switch from a dev build signs you out of websites once.
- **Check the download.** Fetch the DMG from the public link and run `shasum -a 256 -c Wink.dmg.sha256` and `spctl -a -t open --context context:primary-signature -vv Wink.dmg`.
