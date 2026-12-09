#!/bin/bash
# Puts what ./release.sh made on GitHub as a release: tagged v<version>, with
# Porto.dmg for people and Porto-<build>.zip, update.json and appcast.xml for
# updaters. The newest release is the one the download link and every
# updater read; older ones stay listed, and their archives keep their addresses.
#
#   ./publish.sh           asks first
#   ./publish.sh --yes     doesn't
#   ./publish.sh --check   only says whether the release may be published; uploads nothing
#
# Nothing is uploaded unless scripts/release-guard.sh passes on the files
# themselves, right before the upload. Needs the GitHub CLI, signed in to an
# account that can publish to the repository.
set -euo pipefail
cd "$(dirname "$0")"

OUT="${PORTO_RELEASE_DIR:-.build/release}"
YES=0 CHECK=0
for argument in "$@"; do
    case "${argument}" in
        --yes) YES=1 ;;
        --check) CHECK=1 ;;
        *) echo "Usage: $0 [--yes | --check]" >&2; exit 1 ;;
    esac
done
export PORTO_RELEASE_REPOSITORY="${PORTO_RELEASE_REPOSITORY:-KalonEdge/porto}"

if [[ ! -f "${OUT}/update.json" ]]; then
    echo "No ${OUT}/update.json: run ./release.sh first" >&2
    exit 1
fi
VERSION="$(plutil -extract version raw -o - "${OUT}/update.json")"
BUILD="$(plutil -extract build raw -o - "${OUT}/update.json")"
FILES=("${OUT}/Porto.dmg" "${OUT}/Porto-${BUILD}.zip" "${OUT}/update.json" "${OUT}/appcast.xml")

# The guard, before the question and before anything leaves this Mac.
scripts/release-guard.sh "${OUT}"
if [[ "${CHECK}" == 1 ]]; then
    exit 0
fi

if [[ "${YES}" == 0 ]]; then
    read -r -p "Publish Porto ${VERSION} (${BUILD}) to github.com/${PORTO_RELEASE_REPOSITORY}? [y/N] " answer
    [[ "${answer}" == y ]] || exit 1
fi
gh release create "v${VERSION}" "${FILES[@]}" --repo "${PORTO_RELEASE_REPOSITORY}" \
    --title "Porto ${VERSION}" --notes-file "${OUT}/release-notes.md" --latest
echo "Published https://github.com/${PORTO_RELEASE_REPOSITORY}/releases/tag/v${VERSION}"
