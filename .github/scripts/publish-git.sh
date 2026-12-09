#!/usr/bin/env bash
# Deploy-key git operations for publish.yml's `preflight` and `push` jobs (issue #43). Never
# runs in `pr-pull`, which executes formula Ruby.
#
#   write-key         write $PUBLISH_DEPLOY_KEY to a 0600 file in $RUNNER_TEMP
#   remove-key        delete that file
#   preflight-create  create refs/heads/publish-preflight/<run id>-<attempt> at $GITHUB_SHA
#   preflight-delete  delete that branch again (CREATED=<outcome of preflight-create>)
#   push-main <sha>   fast-forward main to <sha>; no +, no --force
#   ssh-command       print the ssh command git uses (for tests)
#   check-porcelain <flag> <dst-ref> <status>   check `git push --porcelain` output on stdin
#
# GitHub's host key is pinned in github-known-hosts next to this script and never fetched at run
# time. The key only ever reaches ssh through -i; nothing here enables xtrace.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
known_hosts="$here/github-known-hosts"
setup_hint="See the deploy key setup steps in RELEASING.md."

die() {
  echo "::error::$*" >&2
  exit 1
}

key_file() {
  [[ -n "${RUNNER_TEMP:-}" && -d "$RUNNER_TEMP" ]] || die "RUNNER_TEMP is not a directory."
  printf '%s/publish-deploy-key' "$RUNNER_TEMP"
}

remote_url() {
  [[ "${GITHUB_REPOSITORY:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "GITHUB_REPOSITORY is malformed."
  printf 'ssh://git@github.com/%s.git' "$GITHUB_REPOSITORY"
}

ssh_command() {
  local k
  k="$(key_file)"
  printf '/usr/bin/ssh -F /dev/null -i %q -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes' "$k"
  printf ' -o StrictHostKeyChecking=yes -o UserKnownHostsFile=%q -o GlobalKnownHostsFile=/dev/null' "$known_hosts"
  printf ' -o HostKeyAlgorithms=ssh-ed25519 -o UpdateHostKeys=no'
}

# git with the deploy key, no hooks, no ssh agent.
remote_git() {
  local k
  k="$(key_file)"
  [[ -f "$k" && ! -L "$k" ]] || die "The deploy key file is missing. $setup_hint"
  env -u SSH_AUTH_SOCK GIT_SSH_COMMAND="$(ssh_command)" GIT_TERMINAL_PROMPT=0 \
    git -c core.hooksPath=/dev/null -c push.followTags=false "$@"
}

# Reads `git push --porcelain` output; succeeds only if <dst-ref> has the expected flag and status.
# A ref line is "<flag>\t<from>:<to>\t<summary>". The summary must equal <status>, except that
# the status ".." means a fast-forward summary "<old>..<new>" (a forced update has "...").
check_porcelain() {
  local flag="$1" dst="$2" status="$3" line rest refs summary found=""
  while IFS= read -r line; do
    [[ "$line" == "$flag"$'\t'* ]] || continue
    rest="${line#"$flag"$'\t'}"
    [[ "$rest" == *$'\t'* ]] || continue
    refs="${rest%%$'\t'*}"
    summary="${rest#*$'\t'}"
    [[ "$refs" == *":$dst" ]] || continue
    if [[ "$status" == ".." ]]; then
      [[ "$summary" =~ ^[0-9a-f]{7,64}\.\.[0-9a-f]{7,64}$ ]] && found=1
    else
      [[ "$summary" == "$status" ]] && found=1
    fi
  done
  [[ -n "$found" ]]
}

ls_remote_ref() {
  remote_git ls-remote --refs "$(remote_url)" "$1"
}

preflight_branch() {
  [[ "${GITHUB_RUN_ID:-}" =~ ^[0-9]+$ && "${GITHUB_RUN_ATTEMPT:-}" =~ ^[0-9]+$ ]] ||
    die "GITHUB_RUN_ID or GITHUB_RUN_ATTEMPT is malformed."
  printf 'refs/heads/publish-preflight/%s-%s' "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT"
}

push_porcelain() {
  # Prints porcelain output; the exit status is checked by the caller through check_porcelain.
  remote_git push --porcelain "$(remote_url)" "$1" 2>&1 || true
}

cmd="${1:-}"
case "$cmd" in
write-key)
  [[ -n "${PUBLISH_DEPLOY_KEY:-}" ]] ||
    die "PUBLISH_DEPLOY_KEY is empty: the publish environment or its environment secret is missing. $setup_hint"
  k="$(key_file)"
  [[ ! -e "$k" && ! -L "$k" ]] || die "A deploy key file already exists in RUNNER_TEMP."
  key="$PUBLISH_DEPLOY_KEY"
  key="${key//$'\r'/}"
  while [[ "$key" == *$'\n' ]]; do key="${key%$'\n'}"; done
  (umask 077 && printf '%s\n' "$key" >"$k")
  unset key
  mode="$(stat -c '%a' "$k" 2>/dev/null || stat -f '%Lp' "$k")"
  [[ "$mode" == 600 ]] || die "The deploy key file has mode $mode, not 600."
  echo "Wrote the deploy key file (mode 600)."
  ;;
remove-key)
  k="$(key_file)"
  rm -f -- "$k"
  [[ ! -e "$k" ]] || die "Could not delete the deploy key file."
  echo "Deleted the deploy key file."
  ;;
ssh-command)
  ssh_command
  echo
  ;;
check-porcelain)
  [[ $# -eq 4 ]] || die "usage: check-porcelain <flag> <dst-ref> <status>"
  check_porcelain "$2" "$3" "$4"
  ;;
preflight-create)
  branch="$(preflight_branch)"
  [[ "${GITHUB_SHA:-}" =~ ^[0-9a-f]{40}$ ]] || die "GITHUB_SHA is malformed."
  existing="$(ls_remote_ref "$branch")" || die "Could not read the repository over ssh with the deploy key. $setup_hint"
  [[ -z "$existing" ]] || die "$branch already exists; a rerun can't reuse it. Delete it by hand, then dispatch again."
  out="$(push_porcelain "$GITHUB_SHA:$branch")"
  echo "$out"
  check_porcelain '*' "$branch" '[new branch]' <<<"$out" ||
    die "The deploy key could not create $branch. It needs write access. $setup_hint"
  echo "Created $branch with the deploy key."
  ;;
preflight-delete)
  branch="$(preflight_branch)"
  if [[ ! -f "$(key_file)" ]]; then
    [[ "${CREATED:-}" != success ]] || die "$branch was created but the key file is gone; delete the branch by hand."
    echo "No key was loaded, so no branch was created."
    exit 0
  fi
  existing="$(ls_remote_ref "$branch")" || die "Could not read the repository over ssh with the deploy key. $setup_hint"
  if [[ "${CREATED:-}" != success ]]; then
    # Only delete what this attempt created. A leftover stays for a person to look at.
    [[ -z "$existing" ]] || die "$branch exists but this attempt did not create it. Delete it by hand."
    echo "$branch was never created."
    exit 0
  fi
  [[ -n "$existing" ]] || die "$branch was created but is already gone; the write check proves nothing."
  out="$(push_porcelain ":$branch")"
  echo "$out"
  check_porcelain '-' "$branch" '[deleted]' <<<"$out" || die "The deploy key could not delete $branch. $setup_hint"
  [[ -z "$(ls_remote_ref "$branch")" ]] || die "$branch still exists after deleting it."
  echo "Deleted $branch. The deploy key can write to this repository."
  ;;
push-main)
  [[ $# -eq 2 && "$2" =~ ^[0-9a-f]{40}$ ]] || die "usage: push-main <40-character sha>"
  out="$(push_porcelain "$2:refs/heads/main")"
  echo "$out"
  # A space flag is a fast-forward; a rejected or forced update fails here.
  check_porcelain ' ' refs/heads/main '..' <<<"$out" ||
    die "Pushing main failed. If main moved, dispatch publish.yml again. If it was rejected, see RELEASING.md."
  echo "Pushed main to $2."
  ;;
*)
  die "usage: publish-git.sh write-key|remove-key|preflight-create|preflight-delete|push-main <sha>|ssh-command"
  ;;
esac
