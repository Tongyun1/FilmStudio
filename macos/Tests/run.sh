#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
tmp="$(mktemp -d)"
python3 Tests/Fixtures.py "$tmp/port" &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; rm -rf "$tmp"' EXIT
cat > "$tmp/film-ssh" <<'PY'
#!/usr/bin/python3
import os,sys
args=sys.argv[1:]
assert args[0]=='film-host' and args[-1]=='.local/share/filmstudio/data/output/',args
os.execv('/usr/bin/rsync',['rsync']+args[2:-1]+[os.environ['TEST_SOURCE']+'/'])
PY
chmod +x "$tmp/film-ssh"
swiftc -swift-version 5 Sources/{Core,Servers,Connection,Model,Views,ModelHub,Launch}.swift Tests/Test.swift -o .build/tests
.build/tests "$tmp" "$(cat "$tmp/port")" "$@"
test "$(ssh -G -F "$tmp/临时 配置" film-host-comfy 2>/dev/null | grep -c '^localforward ')" = 5
if ssh -G -F "$tmp/临时 配置" film-host 2>/dev/null | grep -q '^localforward '; then exit 1; fi
echo "PASS SSH aliases"
