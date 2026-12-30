#!/bin/bash
# Invoked over authenticated SSH. stdin is the payload, never shell code.
set -euo pipefail
umask 077
export PATH="$HOME/.local/bin:$PATH"
id=$1
[[ $id =~ ^[0-9a-f]{64}$ ]] || exit 64
base="$HOME/.local/share/filmstudio"
mkdir -p "$base/releases"
cd "$base"
tmp=$(mktemp -d "$base/stage.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/input"
echo "$id  $tmp/input" | sha256sum -c - >/dev/null
target="$base/releases/$id"
if [[ ! -e $target ]]; then
    mkdir "$tmp/tree"
    tar xzf "$tmp/input" -C "$tmp/tree"
    mv -T "$tmp/tree" "$target" || test -f "$target/install.py"
fi
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
export no_proxy='*' NO_PROXY='*'
python=python3
if ! python3 -I -c 'import sys;assert sys.version_info >= (3,8)' 2>/dev/null; then
    echo "准备 Python 3.12 引导环境" > "$base/progress"
    wheel=uv-0.12.9-py3-none-manylinux_2_17_x86_64.manylinux2014_x86_64.whl
    hash=5badfd805fd88bf99b4b4f044f6e8f762f1892cab27477f4427bb473e93dd049
    if [[ ! -x "$base/uv" ]]; then
        command -v unzip >/dev/null || { echo "需要 unzip 或 Python 3.8+" >&2; exit 1; }
        for mirror in https://pypi.tuna.tsinghua.edu.cn https://mirrors.aliyun.com/pypi https://pypi.org; do
            idx="$mirror/simple/uv/"
            curl -q --noproxy '*' -fsSL --max-time 30 "$idx" > "$tmp/links" || continue
            href=$(grep -o 'href="[^"]*"' "$tmp/links" | grep -F "/$wheel#sha256=$hash" | head -1 | cut -d '"' -f2 || true)
            [[ -n "$href" ]] || continue
            case "$href" in
              https://*) url=$href ;;
              ../../*) url="$mirror/${href#../../}" ;;
              /*) url="https://${mirror#https://}"; url="${url%/pypi}$href" ;;
              *) continue ;;
            esac
            curl -q --noproxy '*' --proto '=https' -fsSL --max-time 180 "$url" > "$tmp/uv.whl" || continue
            echo "$hash  $tmp/uv.whl" | sha256sum -c - >/dev/null || exit 1
            unzip -p "$tmp/uv.whl" '*/scripts/uv' > "$tmp/uv"
            chmod 700 "$tmp/uv"
            mv "$tmp/uv" "$base/uv"
            break
        done
    fi
    "$base/uv" python install 3.12
    python=$("$base/uv" python find --managed-python 3.12)
fi
exec 8>"$base/installer.lock"
flock -n 8 || { echo '正在安装，请稍后重连'; exit 75; }
"$python" -I -u "$target/install.py" >"$base/install.log" 2>&1 || { tail -8 "$base/install.log" >&2; exit 1; }
tail -1 "$base/install.log"
