#!/usr/bin/env bash
# Puts Go, a tar and an openssl into the emulator, for the tests that make programs, archives and TLS servers while they
# run. Go is made on this Mac from the sources it was installed with; nothing is downloaded. Once per emulator.
# Usage: test-tools.sh
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
SERIAL="${ANDROID_SERIAL:-emulator-5580}" HERE="$INDIUM_SCRATCH/device/tools" THERE=/data/local/tmp/indium/tools
root="$(go env GOROOT)"
export GOCACHE="$INDIUM_SCRATCH/go-cache" GOPATH="$INDIUM_SCRATCH/go-path" GOTOOLCHAIN=local
mkdir -p "$HERE/bin" "$HERE/go/bin" "$HERE/go/pkg/tool/linux_arm64" "$HERE/go/src/cmd"
for tool in compile link asm; do
    GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags=-s -o "$HERE/go/pkg/tool/linux_arm64/$tool" "cmd/$tool"
done
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags=-s -o "$HERE/go/bin/go" cmd/go
cp "$root/VERSION" "$root/go.env" "$HERE/go/"
rsync -a "$root/pkg/include" "$HERE/go/pkg/"
rsync -a --exclude testdata --exclude '*_test.go' --exclude cmd/ "$root/src" "$HERE/go/"
cat > "$HERE/bin/go" <<'GO'
#!/system/bin/sh
t="$(dirname "$(dirname "$(readlink -f "$0")")")"
export GOROOT="$t/go" GOCACHE="$t/cache" GOPATH="$t/path" GOTMPDIR="${TMPDIR:-/data/local/tmp}" GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off GOTELEMETRY=off GOFLAGS=
exec "$t/go/bin/go" "$@"
GO
cat > "$HERE/bin/bash" <<'BASH'
#!/system/bin/sh
# Only for the samples' build.sh, which want Python too: what they make was made on the Mac.
exec cp "$(dirname "$0")/../made/$(basename "$(dirname "$1")").zip" "$2"
BASH
# zip -qr <archive> <folder>
work="$(mktemp -d)"
cat > "$work/main.go" <<'ZIP'
package main

import (
	"archive/zip"
	"io"
	"os"
	"path/filepath"
)

func check(err error) {
	if err != nil {
		panic(err)
	}
}

func main() {
	out, err := os.Create(os.Args[2])
	check(err)
	w := zip.NewWriter(out)
	check(filepath.Walk(os.Args[3], func(path string, info os.FileInfo, err error) error {
		check(err)
		head, err := zip.FileInfoHeader(info)
		check(err)
		head.Name, head.Method = path, zip.Deflate
		if info.IsDir() {
			head.Name += "/"
		}
		to, err := w.CreateHeader(head)
		check(err)
		if info.Mode().IsRegular() {
			from, err := os.Open(path)
			check(err)
			_, err = io.Copy(to, from)
			check(err)
			check(from.Close())
		}
		return nil
	}))
	check(w.Close())
	check(out.Close())
}
ZIP
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags=-s -o "$HERE/bin/zip" "$work/main.go"
# tar -czf or -cf <archive> [-C <folder>] <name>..., as the tests ask for it: all files are root's. (Android's own differs from
# one version to the next.)
cat > "$work/main.go" <<'TAR'
package main

import (
	"archive/tar"
	"compress/gzip"
	"io"
	"os"
	"path/filepath"
	"strings"
)

func check(err error) {
	if err != nil {
		panic(err)
	}
}

func main() {
	var out io.WriteCloser
	folder, packs := ".", false
	names := []string{}
	for rest := os.Args[1:]; len(rest) > 0; rest = rest[1:] {
		switch one := rest[0]; {
		case one == "--uid" || one == "--gid":
			rest = rest[1:]
		case strings.HasPrefix(one, "--"):
		case one == "-C":
			folder, rest = rest[1], rest[1:]
		case strings.HasPrefix(one, "-"):
			file, err := os.Create(rest[1])
			check(err)
			out, packs, rest = file, strings.Contains(one, "z"), rest[1:]
		default:
			names = append(names, one)
		}
	}
	to := out
	if packs {
		to = gzip.NewWriter(out)
	}
	w := tar.NewWriter(to)
	check(os.Chdir(folder))
	for _, name := range names {
		check(filepath.Walk(name, func(path string, info os.FileInfo, err error) error {
			check(err)
			link := ""
			if info.Mode()&os.ModeSymlink != 0 {
				link, err = os.Readlink(path)
				check(err)
			}
			head, err := tar.FileInfoHeader(info, link)
			check(err)
			head.Name, head.Uid, head.Gid, head.Uname, head.Gname = path, 0, 0, "root", "root"
			if name == "." && path != "." {
				head.Name = "./" + path
			}
			if info.IsDir() {
				head.Name += "/"
			}
			check(w.WriteHeader(head))
			if info.Mode().IsRegular() {
				from, err := os.Open(path)
				check(err)
				_, err = io.Copy(w, from)
				check(err)
				check(from.Close())
			}
			return nil
		}))
	}
	check(w.Close())
	if packs {
		check(to.Close())
	}
	check(out.Close())
}
TAR
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags=-s -o "$HERE/bin/tar" "$work/main.go"
# openssl req (a certificate for localhost, signed by itself) and openssl s_server, as the tests ask for them.
cat > "$work/main.go" <<'OPENSSL'
package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"net/http"
	"os"
	"time"
)

func check(err error) {
	if err != nil {
		panic(err)
	}
}

func main() {
	given := map[string]string{}
	for i := 2; i+1 < len(os.Args); i++ {
		given[os.Args[i]] = os.Args[i+1]
	}
	if os.Args[1] == "s_server" {
		server := http.Server{Addr: "127.0.0.1:" + given["-accept"], TLSConfig: &tls.Config{}}
		check(server.ListenAndServeTLS(given["-cert"], given["-key"]))
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	check(err)
	about := x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "localhost"}, DNSNames: []string{"localhost"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(24 * time.Hour)}
	made, err := x509.CreateCertificate(rand.Reader, &about, &about, &key.PublicKey, key)
	check(err)
	secret, err := x509.MarshalPKCS8PrivateKey(key)
	check(err)
	check(os.WriteFile(given["-out"], pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: made}), 0o600))
	check(os.WriteFile(given["-keyout"], pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: secret}), 0o600))
}
OPENSSL
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags=-s -o "$HERE/bin/openssl" "$work/main.go"
rm -r "$work"
mkdir -p "$HERE/made"
for sample in linux-fetch; do bash "$INDIUM_ROOT/Samples/indium-plugin-$sample/build.sh" "$HERE/made/indium-plugin-$sample.zip" > /dev/null; done
adb -s "$SERIAL" shell mkdir -p "$(dirname "$THERE")"
adb -s "$SERIAL" push --sync "$HERE" "$(dirname "$THERE")/" > /dev/null
adb -s "$SERIAL" shell "chmod 755 $THERE/bin/* $THERE/go/bin/* $THERE/go/pkg/tool/linux_arm64/* && $THERE/bin/go version"
