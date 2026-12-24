#!/usr/bin/env bash
# Usage: review-comment.sh <base-sha> <head-sha> <out-dir>
#
# For every lists/<list>/plugins/*.json a PR changes: get the plugin's bundle the way publishing will,
# then describe the change for reviewers. Writes:
#   <out-dir>/comment.md              PR comment body (Markdown)
#   <out-dir>/bundles/<list>-<id>.tar the bundles, so reviewers can download and inspect them
#   <out-dir>/status                  "ok", or "failed" if any plugin did not pass
#
# Runs untrusted build code via build-plugin.sh: only use it in jobs without secrets.
set -euo pipefail

base="$1"
head="$2"
here="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$3"
out="$(cd "$3" && pwd)"
mkdir -p "$out/bundles" "$out/work" "$out/previous"
md="$out/comment.md"
: > "$md"
status=ok

say() { printf '%s\n' "$*" >> "$md"; }
# Text from the plugin or the PR, made safe for a table cell.
cell() { tr -d '\n\r`|<>' | cut -c1-200; }
details() { say "<details><summary>$1</summary>"; say ""; say '```'"$2"; cat >> "$md"; say '```'; say "</details>"; say ""; }

say "<!-- market-review -->"
say "## Plug-in review report"
say ""
say "Commit reviewed: \`$head\`."
say ""

others="$(git diff --name-only "$base...$head" | grep -vE '^lists/[a-z0-9]+/plugins/[^/]+\.json$' || true)"
if [[ -n "$others" ]]; then
  say "> **Careful: this PR also changes the files below. If \`scripts/\`, \`.github/\`, \`pages/\` or \`market.json\` are among them, this report was made by the PR's own code and can't be trusted. Review them by hand, line by line.**"
  while IFS= read -r file; do say "> - \`$file\`"; done <<< "$others"
  say ""
fi

# What people will see of the plugin, and what it may do.
about='del(.bundle.urls, .release.commit, .source.commit, .bundle.sha256, .bundle.size)'

while IFS=$'\t' read -r change file; do
  [[ -n "$file" ]] || continue
  id="$(basename "$file" .json)"
  list="$(cut -d/ -f2 <<< "$file")"
  key="$list-$id"
  if [[ "$change" == D ]]; then
    status=failed
    say "### \`$list/$id\`: removed (not allowed)"
    say "The record of a published plug-in can't be deleted. To take it down, add \`\"minimumVersion\": \"inf\"\` (and the reason in \`revocationReason\`, if you like): it can't be installed any more, and apps that have it tell their users."
    say ""
    continue
  fi
  if [[ ! -e "$out/previous/$list.done" ]]; then
    "$here/fetch-previous.sh" "$list" "$out/previous"
    touch "$out/previous/$list.done"
  fi
  old="null"
  if [[ -f "$out/previous/$list.json" ]]; then old="$(jq -c --arg id "$id" 'first(.plugins[] | select(.id == $id)) // null' "$out/previous/$list.json")"; fi

  # Revocation: "minimumVersion" pulls every older version ("inf" pulls all of them).
  minimum="$(jq -r '.minimumVersion // empty' "$file")"
  if [[ "$minimum" != "$(jq -r '.minimumVersion // empty' <<< "$old")" ]]; then
    reason="$(jq -r '.revocationReason // "not given"' "$file" | cell)"
    if [[ "$minimum" == inf ]]; then
      say "### \`$list/$id\`: taken down"
      say "No version can be installed any more. Installed ones keep working, and the app tells the user. The reason users see: $reason"
    elif [[ -n "$minimum" ]]; then
      say "### \`$list/$id\`: versions before $(cell <<< "$minimum") revoked"
      say "Installed ones keep working, and the app asks to update. The reason users see: $reason"
    else
      say "### \`$list/$id\`: no longer revoked"
      say "The versions revoked before can be installed again. Please make sure this is what is wanted."
    fi
    say ""
  fi
  if [[ "$minimum" == inf ]]; then continue; fi

  if ! "$here/build-plugin.sh" "$list" "$id" "$out/work/$list" "$out/previous" "$out/work/$key.userscript.md" 2> "$out/work/$key.log"; then
    status=failed
    say "### \`$list/$id\`: did not pass"
    tail -n 40 "$out/work/$key.log" | details "Reason (last 40 lines of the log)" ""
    continue
  fi
  listing="$out/work/$list/$id.listing.json"
  cp "$out/work/$list/$id.tar" "$out/bundles/$key.tar"
  get() { jq -r "$1" "$listing" | cell; }
  was() { jq -r "$1" <<< "$old" | cell; }

  # Anything beyond "the same author, nothing new asked for, built from source" gets a full review.
  reasons=()
  [[ "$old" == null ]] && reasons+=("new plug-in")
  origin="$(get '.release.origin')"
  if [[ "$origin" == prebuilt ]]; then
    reasons+=("a file built by the author")
    if [[ "$(was '.release.origin')" == build ]]; then reasons+=("**built from source before, now by the author**"); fi
  fi
  if [[ "$old" != null ]]; then
    [[ "$(get '.source.repo')" != "$(was '.source.repo')" ]] && reasons+=("another repository")
    [[ "$(jq -cS '.permissions' "$listing")" != "$(jq -cS '.permissions' <<< "$old")" ]] && reasons+=("permissions changed")
    [[ "$(jq -cS '.envs' "$listing")" != "$(jq -cS '.envs' <<< "$old")" ]] && reasons+=("environments changed")
  fi
  daemon="$(get '.type // empty')"
  [[ "$daemon" == daemon ]] && reasons+=("daemon: check that it keeps to each task's firewall")
  warnings=0
  if [[ -s "$out/work/$key.userscript.md" ]]; then
    warnings="$(sed -n '1s/^<!-- userscript-warnings: \([0-9]*\) -->$/\1/p' "$out/work/$key.userscript.md")"
    (( ${warnings:-1} > 0 )) && reasons+=("userscript report: ${warnings:-?} to look at")
  fi

  if [[ "$old" == null ]]; then say "### \`$list/$id\`: new plug-in \"$(get '.name')\" $(get '.version')"
  else say "### \`$list/$id\`: \"$(get '.name')\" $(was '.version') -> $(get '.version')"; fi
  if (( ${#reasons[@]} > 0 )); then
    joined=""
    for reason in "${reasons[@]}"; do joined+="${joined:+, }$reason"; done
    say "**Review: full** ($joined)"
  else
    say "**Review: light** (the same author, built from source, no new permissions)"
  fi
  if [[ "$origin" == prebuilt ]]; then
    say ""
    say "> **This bundle was not rebuilt: merging means trusting the author.** See below what is in it and who the author is."
  fi
  if [[ "$daemon" == daemon ]]; then
    say ""
    say "> **This is a daemon plug-in. The app can't tell which task a connection of it belongs to, so only the plug-in itself can keep to each task's firewall.** Go through its code as the README's section on daemons and task firewalls says."
  fi
  say ""
  say "| Item | Content |"
  say "|---|---|"
  case "$origin:$(get '.release.closedSource // false'):$(get '.release.verified.by // empty')" in
    build:*) say "| Published as | built from source |" ;;
    prebuilt:true:*) say "| Published as | the author's file, **source not public** |" ;;
    prebuilt:false:) say "| Published as | the author's file, not checked against the source |" ;;
    *) say "| Published as | the author's file; $(get '.release.verified.by') says a rebuild gives the same file, please confirm |" ;;
  esac
  say "| Author's signature | verified: \`$(get '.release.authorKey')\` |"
  say "| Summary | $(get '.summary') |"
  # Every name people may see: a translation can say something else than the original.
  names="$(jq -r '(.locales // {}) | to_entries | map("\(.key): \(.value.name // "(as the original)") - \(.value.summary // "(as the original)")") | join("; ")' "$listing" | cell)"
  if [[ -n "$names" ]]; then
    say "| Language | original $(get '.language // "not given"'), default $(get '.defaultLanguage // "not given"') |"
    say "| Other languages | $names |"
  fi
  where="Source"
  if [[ "$(get '.release.closedSource // false')" == true ]]; then where="Publishing repository (no source)"; fi
  web="$(get '.source.repo')"; web="${web%.git}"
  commit="$(get '.source.commit')"
  if [[ "$old" != null && "$web" == https://github.com/* && "$(get '.source.repo')" == "$(was '.source.repo')" ]]; then
    say "| $where | [$(was '.source.commit[0:12]')...${commit:0:12}]($web/compare/$(was '.source.commit')...$commit) |"
  else
    say "| $where | [${commit:0:12}]($web/tree/$commit) |"
  fi
  say "| Bundle | $(get '.bundle.size') bytes, sha256 \`$(get '.bundle.sha256')\`$(grep -qx 'reused=true' "$out/work/$list/$id.info" && echo " (the same file as published before)") |"
  say ""
  { diff -u --label "now" --label "this PR" <(jq -S "$about" <<< "$old") <(jq -S "$about" "$listing") || true; } | details "Changes to the plug-in's record and permissions" diff

  # Without a source diff to read, the bundle itself is what there is to look at.
  new_files="$out/work/$key.new"; old_files="$out/work/$key.old"
  mkdir -p "$new_files" "$old_files"
  tar -xf "$out/bundles/$key.tar" -C "$new_files"
  if [[ "$old" != null ]] && jq -e '.bundle' <<< "$old" > /dev/null; then
    if curl -fsS -L -o "$out/work/$key.old.tar" "$(jq -r '.bundle.urls[0]' <<< "$old")" 2> /dev/null \
      && [[ "$(shasum -a 256 "$out/work/$key.old.tar" | cut -d' ' -f1)" == "$(jq -r '.bundle.sha256' <<< "$old")" ]]; then
      tar -xf "$out/work/$key.old.tar" -C "$old_files"
    fi
  fi
  (cd "$new_files" && find . -type f -exec wc -c {} + | sed 's/^ *//' | head -n 200) | tr -d '`' | details "Files in the bundle" ""
  if [[ "$old" != null ]]; then
    { diff -ruN "$old_files" "$new_files" || true; } | sed "s#$out/work/$key\.##g" | cut -c1-300 | head -n 400 | tr -d '`' \
      | details "Changes in the bundle (400 lines at most)" diff
  fi
  if [[ -s "$out/work/$key.userscript.md" ]]; then
    cat "$out/work/$key.userscript.md" >> "$md"
    say ""
  fi
done < <(git diff --name-status --no-renames "$base...$head" -- 'lists/*/plugins/*.json')

# GitHub rejects comments over 65536 characters.
if (( $(wc -c < "$md") > 60000 )); then
  head -c 60000 "$md" > "$md.tmp" && mv "$md.tmp" "$md"
  printf '\n```\n</details>\n\n... (cut because it is too long; the workflow artifact has all of it)\n' >> "$md"
fi
echo "$status" > "$out/status"
