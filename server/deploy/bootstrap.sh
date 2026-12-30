#!/bin/bash
# Invoked over authenticated SSH. stdin is the payload, never shell code.
set -euo pipefail
umask 077
export PATH="$HOME/.local/bin:$PATH"
if [[ ${1-} == --inspect ]]; then
    entry="$HOME/.local/share/filmstudio"
    if [[ ! -d "$entry" || ! -d "$entry/data" ]]; then
        echo 'Linux 路径 · 未找到完整的受管安装，请检查挂载或手动填写新目录。' >&2
        exit 64
    fi
    readlink -e -- "$entry" "$entry/data"
    exit
fi
id=${1-}
[[ $id =~ ^[0-9a-f]{64}$ ]] || exit 64
shift
if [[ $# != 2 && !( $# == 1 && $1 == --saved ) ]]; then
    echo 'Linux 路径 · 必须设置程序和数据目录' >&2
    exit 64
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/input"
echo "$id  $tmp/input" | sha256sum -c - >/dev/null
tar xzf "$tmp/input" -C "$tmp" paths.py
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
export no_proxy='*' NO_PROXY='*'
python=python3
if ! python3 -I -c 'import sys;assert sys.version_info >= (3,8)' 2>/dev/null; then
    base="$tmp"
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
            break
        done
    fi
    "$base/uv" python install 3.12
    python=$("$base/uv" python find --managed-python 3.12)
fi
base=$("$python" -I "$tmp/paths.py" "$@")
cd "$base"
exec 8>"$base/installer.lock"
flock -n 8 || { echo '正在安装，请稍后重连'; exit 75; }
mkdir -p "$base/releases"
target="$base/releases/$id"
if [[ ! -e $target ]]; then
    stage=$(mktemp -d "$base/stage.XXXXXXXX")
    trap 'rm -rf "$tmp" "$stage"' EXIT
    tar xzf "$tmp/input" -C "$stage"
    mv -T "$stage" "$target"
fi
"$python" -I -u "$target/install.py" >"$base/install.log" 2>&1 || { tail -8 "$base/install.log" >&2; exit 1; }
tail -1 "$base/install.log"
