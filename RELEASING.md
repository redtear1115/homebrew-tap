# Releasing

A version-bump PR updates `url` and `sha256` in `Formula/marsdawn.rb` and removes the whole
`bottle do` block and any `revision` line. CI builds the new bottle, and `publish.yml` runs
`brew pr-pull` to upload it and add the new block to main.

Keep the PR in draft until `brew pr-pull` closes it. Never mark it ready for review, press
**Merge**, or run `gh pr merge`. There is no `pr-pull` label that publishes. Publish only by
manually dispatching the workflow with the PR number and its verified 40-character head SHA.

```sh
gh workflow run publish.yml -R redtear1115/homebrew-tap -f pull_request=<n> -f head_sha=<40-char sha>
```

See the [full release procedure](https://github.com/redtear1115/mars-dawn-kit/blob/main/RELEASING.md).

## If the bottle version check fails

- **On a version-bump PR**, a stale `bottle do` block must be deleted in full. For other failures,
  follow the error annotation.
- **On main**, a missing or stale bottle block means users cannot get the bottle for the current
  version. A hand merge can cause this. If the stale block is still present, open a PR removing
  it and publish that PR. If the block is already missing, open a PR with a harmless formula
  change such as a comment line so CI builds a bottle, then publish that PR. The comment-only
  recovery path has not been exercised yet.

The check cannot stop the Merge button for a bump PR that correctly removes the bottle block.
The push check turns red on main immediately after that merge.

## Release checklist

1. Open a draft bump PR that updates `url` and `sha256` and removes the whole bottle block and any
   `revision` line.
2. Confirm all checks are green on the PR head SHA. Have a verifier who did not write the PR
   confirm that SHA.
3. Get the owner's authorization to publish.
4. Dispatch `publish.yml` with the verified head SHA and check that the workflow succeeds.
5. Run `release-pour-check.yml` and confirm that both the macOS 15 and macOS 26 jobs succeed.
6. On a Mac, run `brew update && brew info marsdawn` and compare the printed stable version with
   the released tag. This confirms the version only.
