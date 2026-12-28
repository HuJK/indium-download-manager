#!/usr/bin/env bash
# On a Linux machine: a source of Flatpaks, which is a folder that lies on a website and brings updates. (Not in use: the .flatpak itself is given out.)
#   flatpak-source.sh FOLDER ADDRESS KEY FLATPAK...
# FOLDER   the source. One that is there gets the new version beside those it has (KEEP of them, default 3)
# ADDRESS  where it is going to be: https://indium-app.github.io/flatpak
# KEY      the name or number of the key it is signed with, in GNUPGHOME. It has to be the same one always: who has the source trusts no other
# FLATPAK  Indium-VERSION-linux-CPU.flatpak of flatpak.sh, one for each processor
# In the folder: repo/, indium.flatpakrepo (the source), indium.flatpakref (the app of it). Beside it, in FOLDER-files, the files that are given
# out: signed, and with the source in them, so that who installs one gets the updates, too.
set -euo pipefail
[[ $# -ge 4 ]] || { sed -n '2,9s/^# \{0,1\}//p' "$0"; exit 1; }
folder="$1" address="${2%/}" key="$3"; shift 3
id=org.hujk.indium flathub=https://dl.flathub.org/repo/flathub.flatpakrepo files="${folder%/}-files" repo="$folder/repo"
export GNUPGHOME="${GNUPGHOME:-$HOME/.gnupg}"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
quietly() { "$@" > "$work/log" 2>&1 || { cat "$work/log"; exit 1; }; }
gpg --batch --export "$key" > "$work/key"; [[ -s "$work/key" ]] || { echo "no such key: $key"; exit 1; }
empty() { mkdir -p "$1"/{objects,refs/heads,refs/remotes,refs/mirrors,state,tmp/cache,extensions}; printf '[core]\nrepo_version=1\nmode=archive-z2\nindexed-deltas=true\n' > "$1/config"; }
[[ -f "$repo/config" ]] || empty "$repo"
empty "$work/new"
mkdir -p "$files"
for file in "$@"; do quietly flatpak build-import-bundle --no-update-summary "$work/new" "$file"; done
# With the version before as its parent: an update brings only what is different.
for ref in $(cd "$work/new/refs/heads" && find "app/$id" -type f); do
    quietly flatpak build-commit-from --no-update-summary --src-repo="$work/new" --src-ref="$ref" --gpg-sign="$key" --gpg-homedir="$GNUPGHOME" "$repo" "$ref"
done
quietly flatpak build-update-repo --title=Indium --homepage=https://indium-app.github.io/ --default-branch=stable --gpg-import="$work/key" \
    --gpg-sign="$key" --gpg-homedir="$GNUPGHOME" --generate-static-deltas --prune --prune-depth=$((${KEEP:-3} - 1)) "$repo"
cat > "$folder/indium.flatpakrepo" <<REPO
[Flatpak Repo]
Title=Indium
Url=$address/repo/
Homepage=https://indium-app.github.io/
DefaultBranch=stable
GPGKey=$(base64 -w0 "$work/key")
REPO
cat > "$folder/indium.flatpakref" <<REF
[Flatpak Ref]
Title=Indium
Name=$id
Branch=stable
Url=$address/repo/
SuggestRemoteName=indium
Homepage=https://indium-app.github.io/
RuntimeRepo=$flathub
IsRuntime=false
GPGKey=$(base64 -w0 "$work/key")
REF
for file in "$@"; do
    case "$file" in *-x64.flatpak) arch=x86_64 ;; *-arm64.flatpak) arch=aarch64 ;; *) echo "for which processor is $file?"; exit 1 ;; esac
    quietly flatpak build-bundle --arch=$arch --repo-url="$address/repo/" --gpg-keys="$work/key" --runtime-repo=$flathub "$repo" "$work/bundle" "$id" stable
    mv -f "$work/bundle" "$files/$(basename "$file")"
done
echo "$folder: $(du -sm "$folder" | cut -f1) MB, $(find "$folder" -type f | wc -l) files, the largest $(($(find "$folder" -type f -printf '%s\n' | sort -n | tail -1) / 1048576)) MB"
ls -la "$files" | awk 'NR > 3 {print $5, $9}'
