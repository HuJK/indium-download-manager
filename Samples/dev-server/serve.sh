#!/bin/bash
# Local test server for the simulator (which reaches the Mac at localhost):
#   http://localhost:8765/album/<name>      page handled by the sample Gopeed-style resolver
#   http://localhost:8765/show/<name>       sample-media: merged video + signed link (task events)
#   http://localhost:8765/clip/<name>       sample-media: blob URL created only in onStart, like YouTube
#   http://localhost:8765/market/index.json  a dev market signed with a local dev key
# The dev key lives in .devkey (git-ignored). Paste the printed public key into
# Settings > Market list > + (full build), market id "dev".
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PKG="$ROOT/Packages/DMKit"
PORT="${PORT:-8765}"
WWW="$HERE/www"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "==> building market-tool"
swift build --package-path "$PKG" --scratch-path "$PKG/.build-tool" -c release --product market-tool >/dev/null
TOOL="$PKG/.build-tool/release/market-tool"

if [ ! -f "$HERE/.devkey" ]; then
  echo "==> generating dev signing key"
  "$TOOL" keygen 2>/dev/null | awk '/^private:/ {print $2}' > "$HERE/.devkey"
  chmod 600 "$HERE/.devkey"
fi

# 2 MB sample file for the resolver demo.
[ -f "$WWW/files/sub/b.bin" ] || head -c 2097152 /dev/urandom > "$WWW/files/sub/b.bin"

# Separate video and audio tracks (fragmented MP4, like DASH sites serve) for the merge demo.
# Synthetic test pattern and tone, made with ffmpeg if it is installed.
mkdir -p "$WWW/media"
if [ ! -f "$WWW/media/video.m4s" ] || [ ! -f "$WWW/media/audio.m4s" ]; then
  if command -v ffmpeg >/dev/null; then
    echo "==> generating sample media"
    ffmpeg -hide_banner -loglevel error -y -f lavfi -i testsrc2=size=640x360:rate=30 -t 20 \
      -c:v libx264 -pix_fmt yuv420p -g 30 -movflags frag_keyframe+empty_moov+default_base_moof -f mp4 "$WWW/media/video.m4s"
    ffmpeg -hide_banner -loglevel error -y -f lavfi -i sine=frequency=440:duration=20 \
      -c:a aac -b:a 96k -movflags frag_keyframe+empty_moov+default_base_moof -f mp4 "$WWW/media/audio.m4s"
  else
    echo "   (ffmpeg not found: the sample-media merge demo needs $WWW/media/video.m4s and audio.m4s)"
  fi
fi

echo "==> releasing sample plugins"
mkdir -p "$WORK/registry/plugins" "$WORK/bundles"
if [ ! -f "$HERE/.devkey-author" ]; then
  ssh-keygen -q -t ed25519 -N "" -C "indium dev author" -f "$HERE/.devkey-author"
fi
# What an author does with `market-tool publish`, from a throw-away repository and without the network.
release() {
  local src="$WORK/src/$1"
  mkdir -p "$WORK/src" && cp -R "$2" "$src"
  git -C "$src" init -q
  git -C "$src" add -A
  git -C "$src" -c user.name=dev -c user.email=dev@example.invalid -c commit.gpgsign=false commit -qm "$1"
  GIT_AUTHOR_NAME=dev GIT_AUTHOR_EMAIL=dev@example.invalid GIT_COMMITTER_NAME=dev GIT_COMMITTER_EMAIL=dev@example.invalid \
    "$TOOL" release "$src" --key "$HERE/.devkey-author.pub" --repo https://github.com/example/dev-samples --out "$WORK/release" >/dev/null
  cp "$WORK/release/$1.json" "$WORK/registry/plugins/"
  cp "$WORK/release/$1.commit" "$WORK/bundles/"
  cp "$WORK/release/$1"-*.tar "$WORK/bundles/$1.tar"
}
release sample-resolver "$ROOT/Samples/gopeed-sample-resolver"
release sample-media "$ROOT/Samples/gopeed-sample-media"
release hello "$ROOT/Samples/indium-plugin-hello"

echo "==> building and signing the dev market index"
rm -rf "$WWW/market"
"$TOOL" build-index --registry "$WORK/registry" --bundles "$WORK/bundles" \
  --market-id dev --market-name "Development Plug-ins" --serial "$(date +%s)" \
  --bundle-url "http://localhost:$PORT/market/bundles" --expires-days 7 --out "$WWW/market" >/dev/null
"$TOOL" sign --key-file "$HERE/.devkey" "$WWW/market/index.json" >/dev/null

PUBLIC_KEY="$("$TOOL" pubkey --key-file "$HERE/.devkey")"
"$TOOL" verify --pubkey "$PUBLIC_KEY" "$WWW/market/index.json" >/dev/null

echo
echo "Update source (Settings > Update Sources > +, one line):"
echo "  http://localhost:$PORT/market/index.json#key=$PUBLIC_KEY"
echo "Resolver:    http://localhost:$PORT/album/test-album"
echo "Media:       http://localhost:$PORT/show/test-video"
echo "             http://localhost:$PORT/clip/test-clip  (blob URL created in onStart, like YouTube)"
echo
echo "==> serving $WWW on port $PORT (Ctrl-C to stop)"

exec python3 "$HERE/devserver.py" "$PORT"
