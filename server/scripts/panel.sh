#!/bin/bash
set -eu
umask 077
export HOME="$3"
cd "$1"
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy CUDA_VISIBLE_DEVICES
export PATH="$HOME/.local/bin:$PATH" NO_PROXY='*' no_proxy='*'
exec "$1/ComfyUI/.venv/bin/python" -u "$1/scripts/studio_panel.py" >> "$2/panel-v2.log" 2>&1
