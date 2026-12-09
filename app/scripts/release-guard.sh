#!/bin/bash
# What may be published, checked on the files themselves and not on how they
# were made. publish.sh runs this right before it uploads anything and stops
# if it fails, so a build that was only signed, or one whose notarization did
# not finish, cannot go out: the updater would refuse it on every Mac, and
# Gatekeeper would refuse a fresh download.
#
#   scripts/release-guard.sh             checks .build/dist
#   scripts/release-guard.sh <folder>    checks that folder
#
# Every Porto in the release (the one in the updater's archive, the one in the
# disk image) must be signed by our Developer ID under Porto's bundle id,
# notarized, carry its ticket, and be the version and build update.json names.
# The archive must be the size and SHA-256 update.json gives, at the address
# it gives. The disk image must be notarized itself. The appcast for copies of
# Porto 1.0 must be legacy/appcast.xml, its signatures still good for the key
# 1.0 shipped with.
#
# Uploads nothing and changes nothing. Exit 0: publishable. Exit 1: every reason, one per line.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-${ROOT}/.build/dist}"
TEAM="7WL33ZY7R2"
BUNDLE="com.porto.app"
# Where the release is published, and the key Porto 1.0 checks its updates with.
REPOSITORY="${PORTO_RELEASE_REPOSITORY:-KalonEdge/porto}"
LEGACY_KEY="${PORTO_LEGACY_PUBLIC_KEY:-REHoSC5oCUZo51TYFJ+PxjFl5stiWkDSUQyEYy4VySY=}"
REQUIREMENT="anchor apple generic and certificate leaf[subject.OU] = \"${TEAM}\" and identifier \"${BUNDLE}\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
NOTARIZED="source=Notarized Developer ID"

WORK="$(mktemp -d)"
MOUNT=""
cleanup() {
    [[ -n "${MOUNT}" ]] && hdiutil detach "${MOUNT}" -force -quiet 2>/dev/null
    rm -rf "${WORK}"
}
trap cleanup EXIT
REASONS=0
no() {
    echo "  not publishable: $*" >&2
    REASONS=$((REASONS + 1))
}
# Confirming a stapled ticket can ask Apple's servers, and a network blip there is not a broken release.
ticket_ok() {
    for _ in 1 2 3; do
        xcrun stapler validate -q "$1" >/dev/null 2>&1 && return 0
        sleep 5
    done
    return 1
}
plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null; }
field() { plutil -extract "$1" raw -o - "${OUT}/update.json" 2>/dev/null; }

# porto_ok <Porto.app> <which one>
porto_ok() {
    local app="$1" which="$2"
    [[ -d "${app}" ]] || { no "${which} is missing"; return; }
    codesign --verify --deep --strict -R="${REQUIREMENT}" "${app}" 2>/dev/null \
        || no "${which} is not signed with Porto's Developer ID (team ${TEAM}, ${BUNDLE}), or was changed after signing"
    ticket_ok "${app}" || no "${which} carries no notarization ticket (xcrun stapler validate)"
    local verdict
    verdict="$(spctl --assess --type execute -vv "${app}" 2>&1)"
    grep -q "${NOTARIZED}" <<< "${verdict}" || no "Gatekeeper does not see ${which} as notarized: $(tr '\n' ' ' <<< "${verdict}")"
    [[ "$(plist "${app}" CFBundleIdentifier)" == "${BUNDLE}" ]] || no "${which} is not ${BUNDLE}"
    [[ "$(plist "${app}" CFBundleShortVersionString)" == "${VERSION}" ]] \
        || no "${which} is version $(plist "${app}" CFBundleShortVersionString), update.json says ${VERSION}"
    [[ "$(plist "${app}" CFBundleVersion)" == "${BUILD}" ]] || no "${which} is build $(plist "${app}" CFBundleVersion), update.json says ${BUILD}"
    [[ "$(plist "${app}" PortoUpdateFeed)" == "https://github.com/${REPOSITORY}/releases/latest/download/update.json" ]] \
        || no "${which} reads its updates from '$(plist "${app}" PortoUpdateFeed)', not from ${REPOSITORY}'s releases"
    # Copies of 1.0 refuse an update that no longer names the key; nothing else of Sparkle ships.
    [[ "$(plist "${app}" SUPublicEDKey)" == "${LEGACY_KEY}" ]] || no "${which} does not name the update key Porto 1.0 shipped with (SUPublicEDKey)"
    [[ -z "$(plist "${app}" SUFeedURL)" && ! -e "${app}/Contents/Frameworks/Sparkle.framework" ]] || no "${which} still contains Sparkle"
}

[[ -f "${OUT}/update.json" ]] || { no "no update.json in ${OUT} (release.sh makes the release)"; exit 1; }
VERSION="$(field version)"
BUILD="$(field build)"
[[ -n "${VERSION}" && "${BUILD}" =~ ^[1-9][0-9]*$ ]] || { no "update.json names no version and whole build number"; exit 1; }
NAME="Porto-${BUILD}.zip"
ARCHIVE="${OUT}/${NAME}"
ADDRESS="https://github.com/${REPOSITORY}/releases/download/v${VERSION}/${NAME}"

if [[ -f "${OUT}/NOT-FOR-RELEASE" ]]; then
    no "this build was made to stay on this Mac: $(cat "${OUT}/NOT-FOR-RELEASE")"
fi
[[ "$(field url)" == "${ADDRESS}" ]] || no "update.json points at '$(field url)', not at ${ADDRESS}"
[[ -n "$(field notes)" ]] || no "update.json has no notes (CHANGELOG.md has no section for ${VERSION})"
[[ -n "$(field minimumSystemVersion)" ]] || no "update.json names no minimum macOS"

# The updater's archive: what update.json says it is, and the Porto inside
# it, which is the one every Mac that updates will install.
if [[ -f "${ARCHIVE}" ]]; then
    [[ "$(stat -f %z "${ARCHIVE}")" == "$(field size)" ]] || no "${NAME} is not the size update.json gives"
    [[ "$(shasum -a 256 "${ARCHIVE}" | cut -d' ' -f1)" == "$(field sha256)" ]] || no "${NAME} does not have the SHA-256 update.json gives"
    if ditto -x -k "${ARCHIVE}" "${WORK}/archive" 2>/dev/null; then
        [[ "$(ls -A "${WORK}/archive")" == "Porto.app" ]] || no "${NAME} holds something beside Porto.app"
        porto_ok "${WORK}/archive/Porto.app" "the Porto inside ${NAME}"
    else
        no "${NAME} could not be unpacked"
    fi
else
    no "${NAME} is missing"
fi

# The disk image: notarized itself, and the Porto people drag out of it.
if [[ -f "${OUT}/Porto.dmg" ]]; then
    VERDICT="$(spctl --assess --type open --context context:primary-signature -vv "${OUT}/Porto.dmg" 2>&1)"
    grep -q "${NOTARIZED}" <<< "${VERDICT}" || no "Porto.dmg is not a notarized disk image: $(tr '\n' ' ' <<< "${VERDICT}")"
    ticket_ok "${OUT}/Porto.dmg" || no "Porto.dmg carries no notarization ticket (xcrun stapler validate)"
    mkdir -p "${WORK}/mount"
    if hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "${WORK}/mount" -quiet "${OUT}/Porto.dmg" 2>/dev/null; then
        MOUNT="${WORK}/mount"
        porto_ok "${MOUNT}/Porto.app" "the Porto inside Porto.dmg"
        hdiutil detach "${MOUNT}" -quiet 2>/dev/null || hdiutil detach "${MOUNT}" -force -quiet 2>/dev/null
        MOUNT=""
    else
        no "Porto.dmg could not be opened"
    fi
else
    no "Porto.dmg is missing"
fi

# The appcast for copies of Porto 1.0. Every release carries the same signed
# one (legacy/appcast.xml): it takes 1.0 to the release it names, and Porto's
# own updater does the rest. Its signatures are checked with 1.0's public key,
# and the archive it names is fetched and checked as 1.0 would check it.
if [[ ! -f "${OUT}/appcast.xml" ]]; then
    no "appcast.xml is missing (copies of Porto 1.0 update from it)"
elif ! cmp -s "${OUT}/appcast.xml" "${ROOT}/legacy/appcast.xml"; then
    no "appcast.xml is not legacy/appcast.xml as committed"
else
    ITEM="$(python3 -I - "${OUT}/appcast.xml" <<'PY' 2>/dev/null
import sys
import xml.etree.ElementTree as ET
S = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
items = ET.parse(sys.argv[1]).getroot().findall("./channel/item")
if len(items) != 1:
    sys.exit(1)
enclosure = items[0].find("enclosure")
print(items[0].findtext(S + "version"), enclosure.get("url"), enclosure.get("length"), enclosure.get(S + "edSignature"), sep="\n")
PY
)"
    if [[ -z "${ITEM}" ]]; then
        no "appcast.xml does not describe exactly one update"
    else
        { read -r FEED_BUILD; read -r FEED_URL; read -r FEED_LENGTH; read -r FEED_SIGNATURE; } <<< "${ITEM}"
        swift "${ROOT}/scripts/verify-update-signature.swift" --feed "${LEGACY_KEY}" "${OUT}/appcast.xml" >/dev/null 2>&1 \
            || no "appcast.xml itself is not signed with the key Porto 1.0 shipped with"
        [[ "${FEED_BUILD}" =~ ^[0-9]+$ && "${FEED_BUILD}" -gt 1 && "${FEED_BUILD}" -le "${BUILD}" ]] \
            || no "appcast.xml offers build ${FEED_BUILD}, which isn't between 1.0 and this release"
        BRIDGE=""
        if [[ "${FEED_URL}" == "${ADDRESS}" ]]; then
            BRIDGE="${ARCHIVE}"
        elif [[ "${FEED_URL}" == "https://github.com/${REPOSITORY}/releases/download/v"*"/Porto-${FEED_BUILD}.zip" ]]; then
            BRIDGE="${WORK}/bridge.zip"
            curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 --output "${BRIDGE}" "${FEED_URL}" 2>/dev/null \
                || no "the archive appcast.xml names can't be downloaded: ${FEED_URL}"
        else
            no "appcast.xml points at '${FEED_URL}', not at a Porto archive among ${REPOSITORY}'s releases"
        fi
        if [[ -n "${BRIDGE}" && -f "${BRIDGE}" ]]; then
            [[ "$(stat -f %z "${BRIDGE}")" == "${FEED_LENGTH}" ]] || no "${FEED_URL} isn't the size appcast.xml gives"
            swift "${ROOT}/scripts/verify-update-signature.swift" "${LEGACY_KEY}" "${BRIDGE}" "${FEED_SIGNATURE}" >/dev/null 2>&1 \
                || no "${FEED_URL} doesn't match the signature appcast.xml gives for it"
        fi
    fi
fi

[[ -f "${OUT}/release-notes.md" ]] || no "release-notes.md is missing"

if [[ "${REASONS}" -gt 0 ]]; then
    echo "Porto ${VERSION} (${BUILD}) in ${OUT} is NOT publishable (${REASONS} reason$([[ "${REASONS}" == 1 ]] || echo s) above). Nothing was uploaded." >&2
    echo "Make the release again with ./release.sh ${VERSION} ${BUILD}." >&2
    exit 1
fi
echo "Porto ${VERSION} (${BUILD}) in ${OUT}: signed, notarized and stapled (the updater's archive, the disk image), and described truthfully (update.json, appcast.xml)."
