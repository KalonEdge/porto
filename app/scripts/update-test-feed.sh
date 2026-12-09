#!/bin/bash
# Lays out everything for trying the updater end to end on scratch copies
# (UPDATES.md, "Trying an update"): a feed folder to serve from this Mac, and
# an "installed" Porto that is older than the one in the feed.
#
#   scripts/update-test-feed.sh <new Porto.app> <scratch folder> [port] [path prefix]
#
#   <scratch>/feed/Porto-<build>.zip    the new app, as release.sh archives it
#   <scratch>/feed/update.json          describing it, at http://127.0.0.1:<port>/<prefix><zip>
#   <scratch>/Installed/Porto.app       a copy of the new app relabelled as build <build - 1>,
#                                       version 0.<build - 1>.0, and signed ad hoc again
#   <scratch>/data                      for PORTO_UPDATE_TEST_DIR
#
# The prefix is "drop/" or "norange/" for scripts/update-test-server.py's other
# ways of sending a file. Nothing outside the scratch folder is written, and
# nothing is launched.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [[ $# -lt 2 ]]; then
    echo "Usage: $0 <new Porto.app> <scratch folder> [port] [path prefix]" >&2
    exit 1
fi
NEW="$1" SCRATCH="$2" PORT="${3:-8765}" PREFIX="${4:-}"
PLIST="${NEW}/Contents/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${PLIST}")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${PLIST}")"
MINIMUM="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "${PLIST}")"
if ! [[ "${BUILD}" =~ ^[1-9][0-9]*$ ]]; then
    echo "${NEW} has build '${BUILD}'; the updater orders releases by a whole build number." >&2
    exit 1
fi
OLDER=$((BUILD - 1))
NOTES="$(python3 "${ROOT}/scripts/update-notes.py" "${ROOT}/CHANGELOG.md" "${VERSION}" 2>/dev/null || echo "- A test update")"

mkdir -p "${SCRATCH}/feed" "${SCRATCH}/Installed" "${SCRATCH}/data"
SCRATCH="$(cd "${SCRATCH}" && pwd -P)"
ARCHIVE="${SCRATCH}/feed/Porto-${BUILD}.zip"
rm -rf "${ARCHIVE}" "${SCRATCH}/Installed/Porto.app"
ditto -c -k --sequesterRsrc --keepParent "${NEW}" "${ARCHIVE}"
NOTES="${NOTES}" python3 - "${ARCHIVE}" "${SCRATCH}/feed/update.json" "${VERSION}" "${BUILD}" "${MINIMUM}" "http://127.0.0.1:${PORT}/${PREFIX}" <<'PY'
import hashlib, json, os, sys
archive, out, version, build, minimum, base = sys.argv[1:]
manifest = {
    "version": version,
    "build": int(build),
    "minimumSystemVersion": minimum,
    "url": base + os.path.basename(archive),
    "sha256": hashlib.sha256(open(archive, "rb").read()).hexdigest(),
    "size": os.path.getsize(archive),
    "notes": os.environ["NOTES"],
}
with open(out, "w", encoding="utf-8") as file:
    json.dump(manifest, file, indent=2, ensure_ascii=False)
    file.write("\n")
PY

# The "installed" copy: the same app under an older build. Changing its
# Info.plist breaks its signature, so it is signed again, ad hoc.
ditto "${NEW}" "${SCRATCH}/Installed/Porto.app"
OLD="${SCRATCH}/Installed/Porto.app"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${OLDER}" -c "Set :CFBundleShortVersionString 0.${OLDER}.0" "${OLD}/Contents/Info.plist"
codesign --force --sign - --timestamp=none "${OLD}" 2>/dev/null
codesign --verify --deep --strict "${OLD}"

ADHOC=""
if ! codesign --verify -R='anchor apple generic and certificate leaf[subject.OU] = "7WL33ZY7R2"' "${NEW}" 2>/dev/null; then
    ADHOC=" PORTO_UPDATE_TEST_ALLOW_ADHOC=1"
fi
cat <<TEXT
Feed:      ${SCRATCH}/feed (Porto ${VERSION}, build ${BUILD})
Installed: ${OLD} (build ${OLDER})

Serve the feed:
  python3 ${ROOT}/scripts/update-test-server.py ${SCRATCH}/feed ${PORT}
Open the installed copy against it:
  PORTO_UPDATE_TEST_FEED=http://127.0.0.1:${PORT}/update.json PORTO_UPDATE_TEST_DIR=${SCRATCH}/data${ADHOC} ${OLD}/Contents/MacOS/Porto
TEXT
