#!/bin/bash
# Prepares a release in .build/dist: builds and signs the app, notarizes
# and staples it, packages the disk image, and writes what updaters read.
# Publishes nothing; ./publish.sh does that. See UPDATES.md.
#
#   Porto.dmg            for people
#   Porto-<build>.zip    what updaters download
#   update.json          what Porto reads: version, build, the zip's address, size and SHA-256, and the notes
#   appcast.xml          legacy/appcast.xml, unchanged: takes copies of Porto 1.0 to 1.1.0
#   release-notes.md     the text of the GitHub release
#
#   ./release.sh <version> <build>                    e.g. ./release.sh 1.1.0 2
#   ./release.sh --skip-notarize <version> <build>    signed but not notarized, to try a build on this Mac
#
# A release is refused unless the app and the disk image are signed with the
# Developer ID, notarized and stapled. A --skip-notarize build says so in
# .build/dist/NOT-FOR-RELEASE, and scripts/release-guard.sh, which
# publish.sh runs on the files themselves, refuses it.
set -euo pipefail
cd "$(dirname "$0")"

NOTARIZE=1
if [[ "${1:-}" == "--skip-notarize" ]]; then
    NOTARIZE=0
    shift
fi
if [[ $# -ne 2 ]]; then
    echo "Usage: $0 [--skip-notarize] <version> <build>" >&2
    exit 1
fi
if [[ -f release.env ]]; then
    source release.env
fi
export PORTO_VERSION="$1" PORTO_BUILD="$2"
export PORTO_UPDATE_FEED="${PORTO_UPDATE_FEED:-}" SPARKLE_PUBLIC_KEY="${SPARKLE_PUBLIC_KEY:-}"
export CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY:--}"

TEAM="7WL33ZY7R2"
REQUIREMENT="anchor apple generic and certificate leaf[subject.OU] = \"${TEAM}\" and identifier \"com.porto.app\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
OUT=".build/dist"
APP=".build/Porto.app"
ARCHIVE="Porto-${PORTO_BUILD}.zip"

# ---- Preflight: everything that can fail in a second fails before the build.
REQUIRE_UPDATES=--release python3 scripts/configure.py Info.plist .build/Info.plist
FEED="$(/usr/libexec/PlistBuddy -c 'Print :PortoUpdateFeed' .build/Info.plist)"
# Each release's files keep their own address, so an older archive stays valid;
# update.json and appcast.xml are read from the latest release.
DOWNLOADS="${FEED%/latest/download/update.json}/download/v${PORTO_VERSION}"
if [[ "${DOWNLOADS}" == "${FEED}/download/v${PORTO_VERSION}" ]]; then
    echo "PortoUpdateFeed must end in /releases/latest/download/update.json" >&2
    exit 1
fi
NOTES="$(python3 scripts/update-notes.py CHANGELOG.md "${PORTO_VERSION}")"

# Notarize with a stored notarytool profile, or an App Store Connect API key (CI).
NOTARY=()
if [[ -n "${NOTARYTOOL_PROFILE:-}" ]]; then
    NOTARY=(--keychain-profile "${NOTARYTOOL_PROFILE}")
elif [[ -n "${NOTARY_API_KEY_PATH:-}" ]]; then
    if [[ -z "${NOTARY_API_KEY_ID:-}" || -z "${NOTARY_API_ISSUER_ID:-}" ]]; then
        echo "NOTARY_API_KEY_PATH also needs NOTARY_API_KEY_ID and NOTARY_API_ISSUER_ID." >&2
        exit 1
    fi
    NOTARY=(--key "${NOTARY_API_KEY_PATH}" --key-id "${NOTARY_API_KEY_ID}" --issuer "${NOTARY_API_ISSUER_ID}")
fi
if [[ "${NOTARIZE}" == 1 ]]; then
    if [[ "${CODE_SIGN_IDENTITY}" != "Developer ID Application:"*"(${TEAM})" ]]; then
        echo "A release is signed with the Developer ID Application certificate of team ${TEAM} (CODE_SIGN_IDENTITY)." >&2
        echo "To try a build on this Mac only: $0 --skip-notarize $*" >&2
        exit 1
    fi
    if [[ ${#NOTARY[@]} -eq 0 ]]; then
        echo "A release is notarized: set NOTARYTOOL_PROFILE, or NOTARY_API_KEY_PATH with its key and issuer ids." >&2
        echo "To try a build on this Mac only: $0 --skip-notarize $*" >&2
        exit 1
    fi
fi

notarize() {
    local result id status
    result="$(xcrun notarytool submit "$1" "${NOTARY[@]}" --wait --output-format json)"
    read -r id status < <(python3 -c 'import json, sys; r = json.load(sys.stdin); print(r["id"], r["status"])' <<< "${result}")
    if [[ "${status}" != "Accepted" ]]; then
        xcrun notarytool log "${id}" "${NOTARY[@]}" >&2 || true
        echo "Notarizing $1 ended with status ${status}." >&2
        exit 1
    fi
}
# Gatekeeper's own word that something is notarized, not just signed.
notarized() {
    local verdict
    verdict="$(spctl --assess "${@:2}" -vv "$1" 2>&1)" || true
    if ! grep -q "source=Notarized Developer ID" <<< "${verdict}"; then
        echo "$1 is not notarized: ${verdict}" >&2
        exit 1
    fi
}

./build-app.sh --release
rm -rf "${OUT}"
mkdir -p "${OUT}"

if [[ "${NOTARIZE}" == 1 ]]; then
    codesign --verify --deep --strict -R="${REQUIREMENT}" "${APP}"
    ditto -c -k --sequesterRsrc --keepParent "${APP}" .build/notarize.zip
    notarize .build/notarize.zip
    rm -f .build/notarize.zip
    # A zip can't hold a ticket; the app does, so it opens offline too.
    xcrun stapler staple "${APP}"
    xcrun stapler validate "${APP}"
    notarized "${APP}" --type execute
else
    echo "made with --skip-notarize (not notarized): for this Mac only" > "${OUT}/NOT-FOR-RELEASE"
    echo "warning: not notarizing. This build can't be published, and a released Porto won't update to it." >&2
fi

./make-dmg.sh "${APP}" "${OUT}/Porto.dmg"
if [[ "${NOTARIZE}" == 1 ]]; then
    notarize "${OUT}/Porto.dmg"
    xcrun stapler staple "${OUT}/Porto.dmg"
    xcrun stapler validate "${OUT}/Porto.dmg"
    notarized "${OUT}/Porto.dmg" --type open --context context:primary-signature
fi

# The archive updaters download: the stapled app, exactly as it was checked.
ditto -c -k --sequesterRsrc --keepParent "${APP}" "${OUT}/${ARCHIVE}"
MINIMUM="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "${APP}/Contents/Info.plist")"
NOTES="${NOTES}" python3 - "${OUT}/${ARCHIVE}" "${OUT}/update.json" "${PORTO_VERSION}" "${PORTO_BUILD}" "${MINIMUM}" "${DOWNLOADS}" <<'PY'
import hashlib, json, os, sys
archive, out, version, build, minimum, downloads = sys.argv[1:]
manifest = {
    "version": version,
    "build": int(build),
    "minimumSystemVersion": minimum,
    "url": f"{downloads}/{os.path.basename(archive)}",
    "sha256": hashlib.sha256(open(archive, "rb").read()).hexdigest(),
    "size": os.path.getsize(archive),
    "notes": os.environ["NOTES"],
}
with open(out, "w", encoding="utf-8") as file:
    json.dump(manifest, file, indent=2, ensure_ascii=False)
    file.write("\n")
PY

# Copies of Porto 1.0 read appcast.xml from the latest release. Every release
# carries the same signed one, which takes them to 1.1.0; from there Porto's
# own updater brings them up to date. It is copied as is: no key is needed.
cp legacy/appcast.xml "${OUT}/appcast.xml"

{
    printf '%s\n\n' "${NOTES}"
    printf '**Requirements:** macOS %s or later.\n\n' "${MINIMUM%.0}"
    printf '**Install:** open Porto.dmg and drag Porto into Applications.\n\n'
    printf '**Update:** Porto updates itself, or choose Check for Updates… from its menu.\n'
} > "${OUT}/release-notes.md"

if [[ "${NOTARIZE}" == 1 ]]; then
    scripts/release-guard.sh "${OUT}"
    echo "Prepared Porto ${PORTO_VERSION} (${PORTO_BUILD}) in ${OUT}. Publish it with ./publish.sh"
else
    echo "Prepared a test build of Porto ${PORTO_VERSION} (${PORTO_BUILD}) in ${OUT}. It can't be published."
fi
