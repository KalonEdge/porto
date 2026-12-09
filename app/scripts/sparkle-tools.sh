#!/bin/bash
# Fetches Sparkle's release tools (sign_update, generate_appcast) into
# .build/sparkle-tools and prints that folder. Porto no longer contains
# Sparkle; the tools are only for the appcast that copies of Porto 1.0 read
# (scripts/legacy-appcast.sh).
#
# The archive is the one Sparkle publishes with its 2.10.0 release on GitHub,
# and it is used only if its SHA-256 is the one below, which is the checksum
# Sparkle's own Package.swift pins for that file at tag 2.10.0.
#
#   scripts/sparkle-tools.sh
#   SPARKLE_TOOLS_ARCHIVE=<file> scripts/sparkle-tools.sh    use a copy already on this Mac (same check)
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="2.10.0"
SHA256="17e28312b8e18ab7cdbbe09a6fb28cc55a5479ec6c371dbc07cdecd2a14fd959"
URL="https://github.com/sparkle-project/Sparkle/releases/download/${VERSION}/Sparkle-for-Swift-Package-Manager.zip"
TOOLS=".build/sparkle-tools"
STAMP="${TOOLS}/.sha256"

if [[ -x "${TOOLS}/bin/sign_update" && -x "${TOOLS}/bin/generate_appcast" && "$(cat "${STAMP}" 2>/dev/null)" == "${SHA256}" ]]; then
    echo "${TOOLS}/bin"
    exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
ARCHIVE="${SPARKLE_TOOLS_ARCHIVE:-}"
if [[ -z "${ARCHIVE}" ]]; then
    ARCHIVE="${WORK}/sparkle.zip"
    curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 --output "${ARCHIVE}" "${URL}"
fi
ACTUAL="$(shasum -a 256 "${ARCHIVE}" | cut -d' ' -f1)"
if [[ "${ACTUAL}" != "${SHA256}" ]]; then
    echo "Sparkle ${VERSION} tools: SHA-256 is ${ACTUAL}, expected ${SHA256}. Not used." >&2
    exit 1
fi
rm -rf "${TOOLS}"
mkdir -p "${TOOLS}"
unzip -q "${ARCHIVE}" bin/sign_update bin/generate_appcast -d "${TOOLS}"
echo "${SHA256}" > "${STAMP}"
echo "${TOOLS}/bin"
