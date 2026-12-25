# Releasing

A version-bump PR updates `url` and `sha256` in `Formula/marsdawn.rb` and removes the whole
`bottle do` block and any `revision` line. CI builds the new bottle, and `publish.yml` runs
`brew pr-pull` to upload it and add the new block to main.

Keep the PR in draft until `brew pr-pull` closes it. Never mark it ready for review, press
**Merge**, or run `gh pr merge`. There is no `pr-pull` label that publishes. Publish only by
manually dispatching the workflow with the PR number and its verified 40-character head SHA.
Both inputs are required.

```sh
gh workflow run publish.yml -R redtear1115/homebrew-tap -f pull_request=<n> -f head_sha=<40-char sha>
```

See the [full release procedure](https://github.com/redtear1115/mars-dawn-kit/blob/main/RELEASING.md).

## How publish.yml works

`publish.yml` has three jobs. Only `preflight` and `push` use the `publish` environment and its
deploy key; the job that runs Homebrew never sees the key.

1. **`preflight`** checks the inputs, loads the deploy key, and proves it can write: it creates the
   branch `publish-preflight/<run id>-<attempt>` and deletes it again. It fails here, before
   anything is uploaded, when the setup below is missing.
2. **`pr-pull`** runs `brew pr-pull` as before (bottle upload to a release, attestation), but no
   longer pushes. It hands the new main commits to the next job as a git bundle artifact.
3. **`push`** runs on a fresh runner. It checks the bundle against the live main and the pull
   request (`.github/scripts/verify-publish-bundle.rb`): only `Formula/*.rb` files the pull request
   changes, the pull request's own content, and nothing but a `bottle do` block added on top. Only
   then does it load the key and fast-forward main. It never forces a push and never rebases.

A pull request that changes `Formula/` gets a red `formula-via-pr-pull` check. That is by design:
it is the check a ruleset can require so the Merge button can't publish a formula.

### When a publish run fails

- **`preflight` failed**: nothing was uploaded. Read the error; it points to the setup step that is
  missing. If it says a `publish-preflight/...` branch was left behind, delete that branch by hand.
- **`push` says main moved, or the pull request head changed**: the bottle is already uploaded, but
  main is unchanged. Don't edit or rebase anything. Dispatch `publish.yml` again with the same
  inputs. Whether `brew pr-pull` accepts a release that already holds the bottle is unverified (未驗).
- **`push` failed at the push itself** (for example the ruleset rejected the deploy key): the bottle
  is uploaded and main is unchanged. Fix the cause, then use **Re-run failed jobs** on that run
  (never **Re-run all jobs**, which runs `brew pr-pull` again). The bundle artifact is kept for 7
  days; check that it is still listed on the run first. Re-running only the `push` job has not
  been exercised yet (未驗).

## If the bottle version check fails

- **On a version-bump PR**, a stale `bottle do` block must be deleted in full. For other failures,
  follow the error annotation.
- **On main**, a missing or stale bottle block means users cannot get the bottle for the current
  version. A hand merge can cause this. If the stale block is still present, open a PR removing
  it and publish that PR. If the block is already missing, open a PR with a harmless formula
  change such as a comment line so CI builds a bottle, then publish that PR. The comment-only
  recovery path has not been exercised yet.

Until the ruleset in setup step 6 exists, nothing stops the Merge button for a bump PR that
correctly removes the bottle block. The push check turns red on main immediately after that merge.

## Release checklist

1. Open a draft bump PR that updates `url` and `sha256` and removes the whole bottle block and any
   `revision` line.
2. Confirm the checks on the PR head SHA. `formula-via-pr-pull` is red on every bump PR by design;
   every other check must be green. Have a verifier who did not write the PR confirm that SHA.
3. Get the owner's authorization to publish.
4. Dispatch `publish.yml` with the verified head SHA and check that all three jobs succeed.
5. Confirm that `bottle-version` on main is green for the commit `publish.yml` pushed.
6. Run `release-pour-check.yml` and confirm that the macOS 26 job succeeds.
7. On a Mac, run `brew update && brew info marsdawn` and compare the printed stable version with
   the released tag. This confirms the version only.

## Deploy key setup (owner only)

The pull request that added the three-job `publish.yml` (issue #43) contains no settings, keys,
secrets or rulesets. It also cannot run `publish.yml`: a pull request can't dispatch it, and
`preflight` and `push` only run on main. Its scripts and workflow rules are checked by
`publish-tests.yml` instead. The owner does these steps by hand, in this order.

As of 2026-12-25, steps 4 and 5 are done: the three-job `publish.yml` is on main and
[run 49807844919](https://github.com/redtear1115/homebrew-tap/actions/runs/49807844919) pushed main
with the deploy key. The ruleset (steps 6 to 8) doesn't exist yet. Re-check step 3 before step 6.

1. Verify the code pull request, but **don't merge it yet**.
2. In a throwaway test repository owned by the same personal account, confirm that a deploy key
   can be added as a ruleset bypass actor (REST actor type `DeployKey`). If it can't, stop here:
   the rest of this plan doesn't work for this repository.
3. Create the key and its home:
   1. Generate a key pair locally:
      `ssh-keygen -t ed25519 -N "" -C homebrew-tap-publish -f ./publish-deploy-key`.
   2. In this repository's **Settings > Deploy keys**, add `publish-deploy-key.pub` and tick
      **Allow write access**. Check that the tick is saved before going on; the local files are
      deleted below and can't be recovered.
   3. In **Settings > Environments**, create the environment `publish`. Under deployment branches
      choose **Selected branches and tags** and add only the branch rule `main`. Don't add a tag
      rule.
   4. In that environment, add the **environment secret** `PUBLISH_DEPLOY_KEY` with the whole
      content of `publish-deploy-key`. Don't add it as a repository secret.
   5. Confirm the repository has exactly one deploy key with write access: this one.
   6. Delete both local files: `rm ./publish-deploy-key ./publish-deploy-key.pub`.
4. Merge the code pull request. From now on `formula-via-pr-pull` is red on every bump PR.
5. At the next release, follow the release checklist and confirm `push` fast-forwards main with
   the deploy key. No new ruleset exists yet.
6. After that release succeeds, first re-check steps 3.3 to 3.5 in the repository settings: the
   `publish` environment allows only the branch `main`, `PUBLISH_DEPLOY_KEY` is an environment
   secret and not a repository secret, and there is exactly one deploy key with write access. An
   environment that a workflow run created by itself has no branch restriction until you add one.
   Then create a **new** ruleset for `main` and leave `protect main` as it
   is:
   - Require the status check `formula-via-pr-pull`, with **GitHub Actions** as its only source.
   - Bypass list: only the deploy key (`DeployKey`, mode **always**). No admin, no role, no
     `exempt` mode.
   - If a tag ruleset exists, don't add the deploy key bypass to it.
   - Outside a release, confirm that a PR changing `Formula/` can't be merged with the button, and
     that a PR changing anything else can.
7. If the next release's `push` is then rejected, set the new ruleset to **Disabled**, use
   **Re-run failed jobs** on that run, and report it. Don't widen the bypass list.
8. To require CI and pull requests on main ([issue #17](https://github.com/redtear1115/homebrew-tap/issues/17)),
   edit the ruleset from step 6, not `protect main`, so one **Disabled** switch still turns off
   everything added here and the deploy key bypass covers it:
   - Add `test-bot`, `install` and `bottle-version` to the required status checks, each with
     **GitHub Actions** as its source. These run on every pull request. Don't require `pour-check`,
     which is skipped on most pull requests, or `pour` from `release-pour-check.yml`, which never
     runs on one. `publish-tests` also runs on every pull request; requiring it is optional.
   - Turn on **Require a pull request before merging** with **0** required approvals. This account
     can't approve its own pull requests.
   - Open a pull request that changes only a document and confirm that the required checks all
     report and it can be merged. If a check stays at "Expected", remove it from the list.

   While `bottle-version` is required, it can block unrelated pull requests if main is broken. Fix
   the formula with `publish.yml`, or set the ruleset to **Disabled** while you fix it.

### Where publish.yml stops

| Setup state | What happens on dispatch |
|---|---|
| Before step 4 | The old single-job `publish.yml` is still on main; none of this applies yet. |
| Step 4 done without step 3 | `preflight` fails at "Load the deploy key": `PUBLISH_DEPLOY_KEY` is empty. Nothing is uploaded. |
| Step 3.2 without **Allow write access** | `preflight` fails creating the `publish-preflight/...` branch. Nothing is uploaded. |
| Dispatched from a branch other than main | `preflight` and `push` are skipped by `if: github.ref == 'refs/heads/main'`, so `pr-pull` is skipped too. |
| Steps 3–5 done, before step 6 | Publishing works. Nothing stops the Merge button yet. |
| Step 6 done, bypass not effective | `push` is rejected after the bottle is uploaded; see step 7. |
| Step 8 done | Same as step 6: the rules added there are in the same ruleset, so the same bypass covers them. |

## Design limits and residual risks

These are known and accepted for now. P levels: P1 is the most serious.

- **Bottle integrity (P2).** Splitting the jobs keeps the key away from Homebrew; it doesn't
  protect the bottle users download. `pr-pull` controls the release tarball, the `sha256` lines in
  the bundle and the attestation, and `push` can only check that the bottle block has the expected
  shape and `root_url`.
- **Key leak scope (P2).** Whoever holds the deploy key can push to all of main, including
  `.github/workflows`. The key is only written to disk in `preflight` and `push`, which run no
  Homebrew code. To revoke it, delete the deploy key in **Settings > Deploy keys**, then delete the
  environment secret.
- **Bypass applies to every deploy key (P2).** A `DeployKey` bypass has no `actor_id`, so any write
  deploy key added later also bypasses the ruleset. Keep exactly one write deploy key (step 3.5).
- **Bypass only proven by a real release (P3, 未驗).** Whether the deploy key bypass works for this
  personal-account repository is only known at the first release after step 6. Step 2 lowers the
  risk; step 7 is the way back.
- **`GITHUB_TOKEN` in `pr-pull` (P4, existing).** `pr-pull` keeps `contents: write` to upload the
  bottle, so it can still change releases and tags. That doesn't match `SECURITY.md` line 15. The
  pull request for issue #43 doesn't change it.
- **Only `Formula/` is guarded (P3).** `formula-via-pr-pull` doesn't stop button merges of other
  files, including workflows.
- **Emergency revert (P4).** Reverting a formula change with the button needs the new ruleset set
  to **Disabled** first. After step 8, so does any direct push to main. Set it back to **Active**
  afterwards.
- **Pushes by the deploy key start workflows (P4).** Unlike `GITHUB_TOKEN` pushes, a deploy key
  push to main triggers `tests.yml`, `bottle-version.yml` and `publish-tests.yml` (seen on the
  0.8.0 release commit).
- **What `push` accepts (P4).** Only changes to existing `Formula/*.rb` files, ending with a bottle
  commit. A pull request that adds, deletes or renames a formula, or changes anything outside
  `Formula/`, can't be published with `publish.yml`.
- **GitHub-hosted runners only.** `publish.yml` must never run on a self-hosted runner: the key
  file and the bundle rely on a fresh, discarded VM for every job.
