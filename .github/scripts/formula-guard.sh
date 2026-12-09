#!/usr/bin/env bash
# The `formula-via-pr-pull` check (issue #43). Fails when the checked-out pull request head
# changes anything under Formula/ compared with origin/main, so a ruleset that requires this
# check stops the Merge button for formula changes. Those are published with publish.yml.
#
# Compares against origin/main, not the pull request's base: the base can be stale or point at
# another branch. Three dots: only what the pull request itself changes since it left main.
# --no-renames: a rename out of Formula/ counts as a deletion there.
#
# File names come from the pull request author, so they are printed only between
# ::stop-commands:: markers, where GitHub doesn't run workflow commands.
set -euo pipefail

if ! git rev-parse --verify --quiet 'origin/main^{commit}' >/dev/null; then
  echo "::error::origin/main is missing. Check out with fetch-depth: 0."
  exit 2
fi

changed="$(mktemp)"
trap 'rm -f "$changed"' EXIT
git diff --name-only --no-renames -z 'origin/main...HEAD' -- Formula/ >"$changed"

if [[ ! -s "$changed" ]]; then
  echo "This pull request changes nothing under Formula/."
  exit 0
fi

token="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
echo "Files under Formula/ changed by this pull request:"
echo "::stop-commands::$token"
tr '\0' '\n' <"$changed"
echo "::$token::"
echo "::error::This pull request changes Formula/. Don't press Merge: publish it with publish.yml as RELEASING.md describes. This check stays red on version-bump pull requests by design."
exit 1
