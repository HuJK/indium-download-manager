#!/usr/bin/env bash
# Usage: push-site.sh <owner/repo> <site-dir> <message>
#
# Makes the main branch of the repository that serves the site hold exactly the files in <site-dir>.
# Needs SITE_DEPLOY_KEY: a deploy key of that repository with write access.
set -euo pipefail

repo="$1"
site="$(cd "$2" && pwd)"
message="$3"
if ! [[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
  echo "market.json: pagesRepo must be owner/repo" >&2
  exit 1
fi
if [[ -z "${SITE_DEPLOY_KEY:-}" ]]; then
  echo "the signing environment has no secret named SITE_DEPLOY_KEY (a deploy key of $repo with write access)" >&2
  exit 1
fi
work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
(umask 077 && printf '%s\n' "$SITE_DEPLOY_KEY" > "$work/key")
# GitHub's own host key (https://api.github.com/meta), so nobody in between can stand in for it.
echo 'github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl' > "$work/hosts"
export GIT_SSH_COMMAND="ssh -i $work/key -o IdentitiesOnly=yes -o UserKnownHostsFile=$work/hosts -o StrictHostKeyChecking=yes"
address="${SITE_REMOTE:-git@github.com:$repo.git}"

git init -q -b main "$work/repo"
git -C "$work/repo" remote add origin "$address"
# An empty repository has no main yet: then this is its first commit.
if [[ -n "$(git -C "$work/repo" ls-remote origin refs/heads/main)" ]]; then
  git -C "$work/repo" fetch -q --depth 1 origin main
  git -C "$work/repo" reset -q --soft FETCH_HEAD
fi
cp -R "$site/." "$work/repo/"
git -C "$work/repo" add -A
if git -C "$work/repo" diff --cached --quiet; then
  echo "nothing changed" >&2
  exit 0
fi
git -C "$work/repo" -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
  commit -q -m "$message"
git -C "$work/repo" push -q origin main
