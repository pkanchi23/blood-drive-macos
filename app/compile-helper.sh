#!/bin/bash
set -euo pipefail
source_dir="$(cd "$(dirname "$0")" && pwd)"
cache="$1"
tmp="$2"
cd "$tmp"
export GOROOT="$tmp/go" GOCACHE="$tmp/cache" GOPATH="$tmp/deps" GOENV=off GOTELEMETRY=off GOTOOLCHAIN=local GOOS=darwin CGO_ENABLED=0 GOMAXPROCS=4
export PATH="$GOROOT/bin:$PATH"
if [ ! -x "$GOROOT/bin/go" ]; then
    curl -fLsS --retry 2 --max-time 200 -o go.tar.gz https://dl.google.com/go/go1.26.12.darwin-arm64.tar.gz
    echo '8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d  go.tar.gz' | shasum -a 256 -c -
    tar -xzf go.tar.gz
fi
go mod download -json github.com/rclone/rclone@v1.76.1 > rclone-mod.json
grep -qF '"Sum": "h1:YreBBzOylSemPwtocvA9+Y1L3W6NbUrLoqqYk4MH2GY="' rclone-mod.json
cd "$GOPATH/pkg/mod/github.com/rclone/rclone@v1.76.1"
for arch in arm64 amd64; do
    GOARCH=$arch nice -n 15 go build -trimpath -buildvcs=false -mod=readonly -ldflags="-s -w -X github.com/rclone/rclone/fs.Version=v1.76.1-relay" -o "$cache/backup-$arch" "$source_dir/backup.go"
    otool -l "$cache/backup-$arch" | grep -A4 LC_BUILD_VERSION
done
go list -mod=readonly -deps -f '{{with .Module}}{{.Dir}}{{end}}' "$source_dir/backup.go" | sort -u > "$tmp/modules.txt"
python3 - "$tmp" "$cache" <<'PY'
import sys,pathlib
tmp,cache=map(pathlib.Path,sys.argv[1:])
with open(cache/'rclone-dependencies.txt','w') as out:
    out.write('Go runtime\n'+(tmp/'go/LICENSE').read_text()+'\n')
    for line in (tmp/'modules.txt').read_text().splitlines():
        if not line.strip(): continue
        p=pathlib.Path(line)
        out.write(str(p.relative_to(tmp/'deps/pkg/mod'))+'\n')
        for doc in sorted(p.iterdir()):
            if doc.is_file() and doc.name.lower().split('.')[0] in ['license','copying','notice','licence','copyright']:
                out.write(doc.read_text(errors='replace')+'\n\n')
PY
