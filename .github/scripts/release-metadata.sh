#!/usr/bin/env bash
set -euo pipefail

read_version() {
  ruby -ryaml -e 'puts YAML.safe_load(STDIN.read).fetch("version")'
}

version=$(read_version < pubspec.yaml)
tag="v$version"
git check-ref-format "refs/tags/$tag"
notes=$(awk -v heading="## $version" '
  /^## / { if (found) exit; found = ($0 == heading); next }
  found { print }
' CHANGELOG.md)
if [[ -z "${notes//[[:space:]]/}" ]]; then
  echo "Missing release notes under '## $version' in CHANGELOG.md" >&2
  exit 1
fi

candidate=false
case "$GITHUB_EVENT_NAME:$GITHUB_REF" in
  push:refs/tags/*)
    if [[ "$GITHUB_REF" != "refs/tags/$tag" ]]; then
      echo "Tag $GITHUB_REF does not match pubspec version $version" >&2
      exit 1
    fi
    git merge-base --is-ancestor HEAD origin/main || {
      echo "Release commit must be on main" >&2
      exit 1
    }
    ;;
  push:refs/heads/main)
    previous_version=$(git show "$BEFORE_SHA:pubspec.yaml" | read_version)
    # Installing this workflow can also release an already-merged version.
    if [[ "$previous_version" != "$version" ]] ||
        ! git cat-file -e "$BEFORE_SHA:.github/workflows/release.yml" 2>/dev/null; then
      candidate=true
    fi
    ;;
  workflow_dispatch:refs/heads/main) candidate=true ;;
esac

delimiter=$(openssl rand -hex 24)
{
  printf 'version=%s\ntag=%s\ncandidate=%s\n' "$version" "$tag" "$candidate"
  printf 'notes<<%s\n%s\n%s\n' "$delimiter" "$notes" "$delimiter"
} >> "$GITHUB_OUTPUT"
