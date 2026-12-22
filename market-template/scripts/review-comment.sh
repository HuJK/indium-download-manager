#!/usr/bin/env bash
# Usage: review-comment.sh <base-sha> <head-sha> <out-dir>
#
# For every lists/<list>/plugins/*.json a PR changes: get the plugin's bundle the way publishing will,
# then describe the change for reviewers. Writes:
#   <out-dir>/comment.md              PR comment body (Markdown, Traditional Chinese)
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
say "## 插件審查報告"
say ""
say "審查的 commit：\`$head\`。"
say ""

others="$(git diff --name-only "$base...$head" | grep -vE '^lists/[a-z0-9]+/plugins/[^/]+\.json$' || true)"
if [[ -n "$others" ]]; then
  say "> **注意：這個 PR 還修改了下列檔案。改到 \`scripts/\`、\`.github/\`、\`pages/\` 或 \`market.json\` 的話，這份報告就是 PR 自己的程式產生的，不可信任，請人工逐行審查。**"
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
    say "### \`$list/$id\`：刪除（不允許）"
    say "上架過的插件不能刪除登錄檔。要下架請加上 \`\"minimumVersion\": \"inf\"\`（可以加 \`revocationReason\` 寫原因）：不能再安裝，已安裝的 app 會提醒使用者。"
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
    reason="$(jq -r '.revocationReason // "沒有寫"' "$file" | cell)"
    if [[ "$minimum" == inf ]]; then
      say "### \`$list/$id\`：下架"
      say "所有版本都不能再安裝，已安裝的照常能用，app 會提醒。使用者看到的原因：$reason"
    elif [[ -n "$minimum" ]]; then
      say "### \`$list/$id\`：撤銷 $(cell <<< "$minimum") 以前的版本"
      say "已安裝的照常能用，app 會提醒更新。使用者看到的原因：$reason"
    else
      say "### \`$list/$id\`：取消撤銷"
      say "之前撤銷的版本又能安裝，請確認這是要的結果。"
    fi
    say ""
  fi
  if [[ "$minimum" == inf ]]; then continue; fi

  if ! "$here/build-plugin.sh" "$list" "$id" "$out/work/$list" "$out/previous" "$out/work/$key.userscript.md" 2> "$out/work/$key.log"; then
    status=failed
    say "### \`$list/$id\`：沒有通過"
    tail -n 40 "$out/work/$key.log" | details "原因（紀錄的最後 40 行）" ""
    continue
  fi
  listing="$out/work/$list/$id.listing.json"
  cp "$out/work/$list/$id.tar" "$out/bundles/$key.tar"
  get() { jq -r "$1" "$listing" | cell; }
  was() { jq -r "$1" <<< "$old" | cell; }

  # Anything beyond "the same author, nothing new asked for, built from source" gets a full review.
  reasons=()
  [[ "$old" == null ]] && reasons+=("新插件")
  origin="$(get '.release.origin')"
  if [[ "$origin" == prebuilt ]]; then
    reasons+=("作者自己編譯的檔案")
    if [[ "$(was '.release.origin')" == build ]]; then reasons+=("**從原始碼編譯改成作者編譯**"); fi
  fi
  if [[ "$old" != null ]]; then
    [[ "$(get '.source.repo')" != "$(was '.source.repo')" ]] && reasons+=("換了 repo")
    [[ "$(jq -cS '.permissions' "$listing")" != "$(jq -cS '.permissions' <<< "$old")" ]] && reasons+=("權限變更")
    [[ "$(jq -cS '.envs' "$listing")" != "$(jq -cS '.envs' <<< "$old")" ]] && reasons+=("執行環境變更")
  fi
  warnings=0
  if [[ -s "$out/work/$key.userscript.md" ]]; then
    warnings="$(sed -n '1s/^<!-- userscript-warnings: \([0-9]*\) -->$/\1/p' "$out/work/$key.userscript.md")"
    (( ${warnings:-1} > 0 )) && reasons+=("使用者腳本報告有 ${warnings:-?} 項要注意")
  fi

  if [[ "$old" == null ]]; then say "### \`$list/$id\`：新插件「$(get '.name')」$(get '.version')"
  else say "### \`$list/$id\`：「$(get '.name')」$(was '.version') → $(get '.version')"; fi
  if (( ${#reasons[@]} > 0 )); then
    joined=""
    for reason in "${reasons[@]}"; do joined+="${joined:+、}$reason"; done
    say "**審查等級：完整審查**（$joined）"
  else
    say "**審查等級：輕量審查**（同一位作者、從原始碼編譯、沒有新的權限）"
  fi
  if [[ "$origin" == prebuilt ]]; then
    say ""
    say "> **這個插件包沒有重新編譯，合併就代表選擇相信作者。** 請看下面的插件包內容和作者是誰。"
  fi
  say ""
  say "| 項目 | 內容 |"
  say "|---|---|"
  case "$origin:$(get '.release.closedSource // false'):$(get '.release.verified.by // empty')" in
    build:*) say "| 上架方式 | 從原始碼編譯 |" ;;
    prebuilt:true:*) say "| 上架方式 | 作者提供的檔案，**未公開原始碼** |" ;;
    prebuilt:false:) say "| 上架方式 | 作者提供的檔案，未核對原始碼 |" ;;
    *) say "| 上架方式 | 作者提供的檔案；$(get '.release.verified.by') 說重新編譯出同一個檔案，請確認 |" ;;
  esac
  say "| 作者簽章 | 已驗證：\`$(get '.release.authorKey')\` |"
  say "| 摘要 | $(get '.summary') |"
  where="原始碼"
  if [[ "$(get '.release.closedSource // false')" == true ]]; then where="發佈用 repo（沒有原始碼）"; fi
  web="$(get '.source.repo')"; web="${web%.git}"
  commit="$(get '.source.commit')"
  if [[ "$old" != null && "$web" == https://github.com/* && "$(get '.source.repo')" == "$(was '.source.repo')" ]]; then
    say "| $where | [$(was '.source.commit[0:12]')...${commit:0:12}]($web/compare/$(was '.source.commit')...$commit) |"
  else
    say "| $where | [${commit:0:12}]($web/tree/$commit) |"
  fi
  say "| 插件包 | $(get '.bundle.size') bytes，sha256 \`$(get '.bundle.sha256')\`$(grep -qx 'reused=true' "$out/work/$list/$id.info" && echo "（已經發佈過的同一個檔案）") |"
  say ""
  { diff -u --label "現在" --label "這個 PR" <(jq -S "$about" <<< "$old") <(jq -S "$about" "$listing") || true; } | details "插件資料和權限的差異" diff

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
  (cd "$new_files" && find . -type f -exec wc -c {} + | sed 's/^ *//' | head -n 200) | tr -d '`' | details "插件包裡的檔案" ""
  if [[ "$old" != null ]]; then
    { diff -ruN "$old_files" "$new_files" || true; } | sed "s#$out/work/$key\.##g" | cut -c1-300 | head -n 400 | tr -d '`' \
      | details "插件包內容的差異（最多 400 行）" diff
  fi
  if [[ -s "$out/work/$key.userscript.md" ]]; then
    cat "$out/work/$key.userscript.md" >> "$md"
    say ""
  fi
done < <(git diff --name-status --no-renames "$base...$head" -- 'lists/*/plugins/*.json')

# GitHub rejects comments over 65536 characters.
if (( $(wc -c < "$md") > 60000 )); then
  head -c 60000 "$md" > "$md.tmp" && mv "$md.tmp" "$md"
  printf '\n```\n</details>\n\n…（內容過長已截斷，完整內容請下載 workflow artifact）\n' >> "$md"
fi
echo "$status" > "$out/status"
