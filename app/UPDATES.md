# Releases and updates

Porto updates itself with its own small updater. Once a day it reads `update.json` from the latest GitHub release; when that names a newer build it downloads the archive in the background, checks it, and installs it when the app quits. People can turn checks or automatic installs off, skip a version, or check by hand, in Settings → About, which also shows the notes of the version on offer.

Local builds need none of this. `./build-app.sh` works without configuration; a build that isn't signed with the Developer ID never updates by itself, and Check for Updates… still works in it.

## What a release is

`./release.sh` leaves these in `.build/dist`, and `./publish.sh` uploads the first four:

| File | For |
| --- | --- |
| `Porto.dmg` | people |
| `Porto-<build>.zip` | updaters: the stapled app, archived with `ditto` |
| `update.json` | Porto 1.1 and later: `version`, `build`, `url`, `sha256`, `size`, `minimumSystemVersion`, `notes` |
| `appcast.xml` | Porto 1.0, which updates through Sparkle: always `legacy/appcast.xml`, unchanged (see below) |
| `release-notes.md` | the text of the GitHub release |

`update.json` and `appcast.xml` are read from `releases/latest/download/`. The archive's address in `update.json` is its own release's, `releases/download/v<version>/Porto-<build>.zip`, so older archives stay valid.

## What Porto checks

What gets installed is decided on the Mac, not by where the files came from.

1. **The feed.** `update.json` is fetched over https from `github.com` only (`PortoUpdateFeed` in Info.plist), redirects are followed only to GitHub's own storage hosts, and the archive it names must be among the same repository's release downloads.
2. **The archive.** Its size and SHA-256 must be the ones `update.json` gives.
3. **Unpacking.** Porto unpacks the zip itself: every entry must sit inside `Porto.app`, nothing is written through a link, no link may point outside the app, and the whole may not exceed 512 MB or 20,000 entries. The unpacked tree is walked once more before anything else looks at it.
4. **The signature**, twice: on the unpacked app, and again on the copy that is about to replace the installed one. macOS must find the signature whole and satisfying `anchor apple generic and certificate leaf[subject.OU] = "7WL33ZY7R2" and identifier "com.porto.app"`, issued as a Developer ID Application certificate.
5. **The build.** It must be the version and build `update.json` names, newer than the one installed, and not below the highest build this Mac has already run (so a superseded release can't be handed out again after a rollback).

Before downloading, Porto checks there is room for what is still to fetch plus the unpacked app. A download that is interrupted goes on from where it stopped (`Range`, with `If-Range` against the server's ETag); Cancel stops it at once and removes what it fetched. If any check fails, everything of that update is removed.

## How it goes in

After Porto has quit, its own executable runs as the installer (`Porto --apply-update <staged app> <installed app>`). It copies the staged app beside the installed one, checks that copy again, and exchanges the two with one atomic `renamex_np(RENAME_SWAP)`: at every instant the app's path holds a whole Porto, so it always opens, even if the Mac loses power mid-update. What an interrupted install left beside the app is removed at the next launch. An install that fails is recorded, said once at the next launch (Settings opens on About), and not tried again until Install Again is pressed. A copy that can't be replaced where it is (opened from the disk image, a read-only folder, a volume that can't exchange atomically) is pointed to the download page instead.

## One-time setup

```bash
cp release.env.example release.env
```

In `release.env` (gitignored), set:

- `SPARKLE_PUBLIC_KEY`: the Ed25519 public key Porto 1.0 shipped with (public, not a secret; see below).
- `PORTO_REPOSITORY`, `PORTO_WEBSITE`: links for About, feedback and the tip jar (`<website>/tip`)
- `CODE_SIGN_IDENTITY` and `NOTARYTOOL_PROFILE`: the Developer ID Application identity and a profile saved with `xcrun notarytool store-credentials`. In CI, use `NOTARY_API_KEY_PATH`, `NOTARY_API_KEY_ID` and `NOTARY_API_ISSUER_ID` instead.
- `PORTO_UPDATE_FEED`: only for a fork; the source Info.plist already names Porto's releases.

## Each release

1. Add a `## <version>` section to `CHANGELOG.md`. It becomes the notes in Settings and the text of the GitHub release (`scripts/update-notes.py`).
2. Prepare it, with a new, higher build number every time:

   ```bash
   ./release.sh 1.1.0 2
   ```

   The script validates the settings (`scripts/configure.py`), builds and signs the app, notarizes and staples the app and the disk image, and refuses to go on unless Gatekeeper sees both as notarized (`spctl`, `stapler validate`). It then writes the archive and `update.json`, copies in `legacy/appcast.xml`, and runs the guard below. It publishes nothing.
3. Publish it:

   ```bash
   ./publish.sh
   ```

   Right before `gh release create`, `scripts/release-guard.sh` checks the files themselves: every Porto in the release (in the archive, in the disk image) is signed by team `7WL33ZY7R2` as `com.porto.app`, notarized, stapled, and the version and build `update.json` names; the archive is the size and SHA-256 `update.json` gives, at the address it gives; the disk image is notarized; and the appcast is `legacy/appcast.xml` byte for byte, its signature good for 1.0's public key, with the archive it names downloaded and checked against its signature. `./publish.sh --check` runs the guard alone.

`./release.sh --skip-notarize <version> <build>` makes a build to try on this Mac. It is marked `NOT-FOR-RELEASE` and the guard refuses it.

## Copies of Porto 1.0

Porto 1.0 updates through Sparkle from `releases/latest/download/appcast.xml`, and that is the only way those copies can reach a newer version. That appcast was made once, for 1.1.0, and signed then with the EdDSA key 1.0 shipped with: `legacy/appcast.xml`. Every release carries it unchanged, so a copy of 1.0 always goes to 1.1.0, and Porto's own updater takes it from there to the latest. No key is used to make a release, and none needs to be kept.

Porto itself no longer contains Sparkle. `SUPublicEDKey` stays in Info.plist because 1.1.0 needed it (Sparkle refuses an update whose app no longer names a public key); later versions are never installed by Sparkle and only carry it along.

`scripts/legacy-appcast.sh` and `scripts/sparkle-tools.sh` make and check a new signed appcast. Releases don't use them; they would only matter to send copies of 1.0 somewhere other than 1.1.0, which needs the private key.

## Trying an update

Everything stays in a scratch folder and on `127.0.0.1`:

```bash
./build-app.sh                                                   # or a release build
scripts/update-test-feed.sh .build/Porto.app /tmp/porto-update   # prints the next two commands
python3 scripts/update-test-server.py /tmp/porto-update/feed 8765
PORTO_UPDATE_TEST_FEED=http://127.0.0.1:8765/update.json PORTO_UPDATE_TEST_DIR=/tmp/porto-update/data \
  PORTO_UPDATE_TEST_ALLOW_ADHOC=1 /tmp/porto-update/Installed/Porto.app/Contents/MacOS/Porto
```

- `PORTO_UPDATE_TEST_FEED`: honoured only for `http(s)://127.0.0.1`. With it, the download and the updater's memory (skipped version, floor, failed install) live in `PORTO_UPDATE_TEST_DIR`, never in Porto's own caches and settings, and checks run every 30 seconds.
- `PORTO_UPDATE_TEST_ALLOW_ADHOC=1`: accepts an ad-hoc signed `com.porto.app`. Honoured only with the test feed, and only by a copy that is not itself signed with the Developer ID: a released Porto never relaxes the rule.
- `PORTO_UPDATE_TEST_FAIL=copy|verify|swap` makes the installer fail at that step; `PORTO_UPDATE_TEST_HOLD=<waiting|copying|verified|swapped>=<file>` makes it write the file and stop there, to end it at exactly that point.

The installer writes what it did to `install.log` in the staging folder (`<PORTO_UPDATE_TEST_DIR>/Update`, or `~/Library/Caches/com.porto.app/Update`).

## Checks

```bash
swift test
python3 scripts/test-configure.py
codesign --verify --deep --strict .build/Porto.app
spctl --assess --verbose=2 .build/Porto.app     # notarized builds: "source=Notarized Developer ID"
./publish.sh --check
```

## Anonymous usage

Copies that share usage (on by default, off in Settings → General) request `https://<website host>/usage/<feature>` at most once a day per feature, plus `active`. The host comes from `PORTO_WEBSITE`, so builds without a website never report. The website's `proxy.ts` answers known features with an empty `204`; count them in your host's request logs.
