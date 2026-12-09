#!/bin/bash
# Writes the Sparkle appcast for copies of Porto 1.0, which only know how to
# update through Sparkle from releases/latest/download/appcast.xml. They take
# the same archive the new updater does, checked their way: an EdDSA signature
# on the archive and on the feed, made with the key 1.0 shipped with. From
# 1.1.0 on Porto updates itself (UPDATES.md) and never reads this file.
# Releases don't run this: they carry legacy/appcast.xml, made with it once.
#
#   scripts/legacy-appcast.sh <Porto-<build>.zip> <download URL prefix> <appcast.xml to write>
#
# SPARKLE_PUBLIC_KEY is the key 1.0 shipped with; the private key is read from
# the login Keychain, or from SPARKLE_PRIVATE_KEY_FILE (CI).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [[ $# -ne 3 ]]; then
    echo "Usage: $0 <archive.zip> <download URL prefix> <appcast.xml>" >&2
    exit 1
fi
ARCHIVE="$1" PREFIX="${2%/}/" OUTPUT="$3"
: "${SPARKLE_PUBLIC_KEY:?SPARKLE_PUBLIC_KEY must be the public key Porto 1.0 shipped with}"
KEY=()
if [[ -n "${SPARKLE_PRIVATE_KEY_FILE:-}" ]]; then
    KEY=(--ed-key-file "${SPARKLE_PRIVATE_KEY_FILE}")
fi
TOOLS="${ROOT}/$("${ROOT}/scripts/sparkle-tools.sh")"

# The archive's signature, checked against the public key before anything is written.
SIGNATURE="$("${TOOLS}/sign_update" ${KEY[@]+"${KEY[@]}"} -p "${ARCHIVE}")"
swift "${ROOT}/scripts/verify-update-signature.swift" "${SPARKLE_PUBLIC_KEY}" "${ARCHIVE}" "${SIGNATURE}"

# The feed describes this one archive: copies of 1.0 only ever need the latest.
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
NAME="$(basename "${ARCHIVE}")"
cp "${ARCHIVE}" "${WORK}/${NAME}"
"${TOOLS}/generate_appcast" ${KEY[@]+"${KEY[@]}"} --download-url-prefix "${PREFIX}" --maximum-deltas 0 -o "${WORK}/appcast.xml" "${WORK}" >&2
# generate_appcast only signs the archive when the app inside names a public
# key, and Sparkle 1.0 refuses an update without one.
if ! grep -q "url=\"${PREFIX}${NAME}\"" "${WORK}/appcast.xml" || ! grep -qF "sparkle:edSignature=\"${SIGNATURE}\"" "${WORK}/appcast.xml"; then
    echo "The appcast doesn't carry ${PREFIX}${NAME} with its signature. Does the app's Info.plist have SUPublicEDKey?" >&2
    exit 1
fi
# Porto 1.0 requires a signed feed (SURequireSignedFeed).
"${TOOLS}/sign_update" ${KEY[@]+"${KEY[@]}"} "${WORK}/appcast.xml" >&2
swift "${ROOT}/scripts/verify-update-signature.swift" --feed "${SPARKLE_PUBLIC_KEY}" "${WORK}/appcast.xml"
cp "${WORK}/appcast.xml" "${OUTPUT}"
echo "Wrote ${OUTPUT} for ${PREFIX}${NAME}"
