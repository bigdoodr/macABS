#!/usr/bin/env bash
# Release notes for the version being released, printed to stdout.
#
#   scripts/release-notes.sh copilot v1.9.0   written by GitHub Copilot CLI
#   scripts/release-notes.sh commits v1.9.0   plain commit list (the backup)
#
# Both cover the commits since the previous app release. "copilot" exits
# non-zero without printing notes if Copilot can't be reached, isn't allowed or
# returns nothing, so the caller can use "commits" instead. It needs the
# `copilot` command and a GITHUB_TOKEN with the copilot-requests permission.
# Used by .github/workflows/release.yml.
set -euo pipefail

mode="${1:-}"
tag="${2:-}"
if [ -z "$tag" ]; then
  echo "usage: $0 copilot|commits <tag>" >&2
  exit 2
fi

# Only app tags (vX.Y.Z). The "abs-vX.Y.Z" tags created by the abs-payload
# workflow must not count as the "previous release". (The current tag may not
# exist yet, so exclude it by name.)
prev="$(git tag --list 'v[0-9]*' --sort=-version:refname | grep -vxF -- "$tag" | sed -n 1p || true)"
range="${prev:+$prev..}HEAD"

case "$mode" in
  commits)
    echo "## What's changed"
    echo
    git log "$range" --no-merges --pretty='- %s'
    ;;

  copilot)
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    {
      printf 'Write concise, user-facing release notes in Markdown for macABS %s.\n\n' "$tag"
      printf '%s\n' 'Write for someone deciding whether to update the app, not for a developer reading commit messages -- describe user-visible effect, not implementation. Use headings like "Fixes" and "Changes" only where relevant, skip empty sections, and do not include a title line. Reply with only the release notes, with no introduction or closing remark.'
      printf '\nCommit log:\n'
      git log "$range" --no-merges
      printf '\nDiffstat:\n'
      git diff "$range" --stat
    } > "$work/prompt.txt"

    # Everything Copilot needs is in the prompt, so it gets no tools at all
    # ("none" matches no tool name) and starts in an empty folder, away from
    # the repository.
    mkdir "$work/empty"
    notes="$(cd "$work/empty" && copilot --silent --no-color --no-ask-user \
      --no-auto-update --no-custom-instructions --disable-builtin-mcps \
      --available-tools none < "$work/prompt.txt")"
    if [ -z "${notes//[[:space:]]/}" ]; then
      echo "Copilot returned no text." >&2
      exit 1
    fi
    printf '%s\n' "$notes"
    ;;

  *)
    echo "unknown mode: $mode" >&2
    exit 2
    ;;
esac
