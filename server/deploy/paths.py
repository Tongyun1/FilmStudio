"""Validate the selected Linux directories before installing or switching releases."""
import fcntl
import json
import os
from pathlib import Path
import re
import sys
import tempfile


def location(value, home):
    if not value.startswith(("/", "~/")) or not re.fullmatch(r"~?/[ \w./-]+", value):
        raise ValueError("请填写绝对路径或 ~/ 下的路径，仅支持文字、数字、空格和 ._-")
    tail = value.split("/", 1)[1]
    if any(p in ("", ".", "..") or p.strip() != p for p in tail.split("/")):
        raise ValueError("请检查空目录名、首尾空格和相对路径")
    dest = ((home / tail) if value.startswith("~/") else Path(value)).resolve()
    if dest == home or dest in home.parents or dest.parent == Path("/") or dest.parts[1] in ("proc", "dev", "sys"):
        raise ValueError("请选择专用子目录，不能使用主目录或系统目录")
    if not re.fullmatch(r"/[ \w./-]+", str(dest)):
        raise ValueError("实际路径包含不支持的字符")
    parent = dest
    while not parent.exists():
        parent = parent.parent
    if not parent.is_dir() or not os.access(parent, os.W_OK | os.X_OK):
        raise ValueError("目录不可写或不是文件夹 · " + str(parent))
    return dest


def exists(path):
    return path.exists() or path.is_symlink()


def confirmed(root):
    marker = root / "paths.json"
    if not marker.is_file() or marker.is_symlink():
        raise ValueError("请先在 Mac 设置并确认两个 Linux 目录")
    pair = json.loads(marker.read_text())
    data = root / "data"
    if not data.is_dir() or pair != [str(root), str(data.resolve(strict=True))]:
        raise ValueError("已确认的路径发生变化，请检查数据盘挂载和链接")
    return data.resolve(strict=True)


def configure(home, args):
    entry = home / ".local/share/filmstudio"
    state = (home / ".local/state/comfy-studio").resolve()
    if args == ["--saved"]:
        root = entry.resolve()
        args = [str(root), str(confirmed(root))]
    if len(args) != 2:
        raise ValueError("必须同时指定程序目录和数据目录")
    root, data = (location(s, home) for s in args)
    if root == data or data in root.parents or (root in data.parents and data != root / "data"):
        raise ValueError("两个目录需独立，仅允许数据目录位于程序目录的 data 子目录")
    for folder in (root, data):
        if state == folder or state in folder.parents or folder in state.parents:
            raise ValueError("请避开电影工坊的运行状态目录")
    if exists(entry):
        if not entry.is_dir() or entry.resolve(strict=True) != root:
            raise ValueError("程序目录与已有安装不符，请读取已有路径或检查挂载")
    elif root != entry and any(entry == p or entry in p.parents or p in entry.parents for p in (root, data)):
        raise ValueError("请勿占用电影工坊的固定入口")
    marker = root / "paths.json"
    current = root / "current"
    link = root / "data"
    if root.exists():
        if root.stat().st_uid != os.geteuid() or root.stat().st_mode & 0o022:
            raise ValueError("程序目录须归当前用户所有，且其他用户不可写")
        if exists(marker):
            if confirmed(root) != data:
                raise ValueError("数据目录与已确认路径不符，请读取已有路径")
        if exists(current):
            if not (current.is_symlink() and current.resolve().parent == root / "releases"
                    and (current / "install.py").is_file() and (current / "ready").is_file()
                    and link.is_dir() and (current / "data").is_dir()
                    and (current / "data").resolve() == data == link.resolve()):
                raise ValueError("已有安装或数据盘路径不符，请读取已有路径并检查挂载")
        elif not exists(marker) and any(p.name != "legacy" or not p.is_symlink() for p in root.iterdir()):
            raise ValueError("程序目录非空，请指定空目录或已有的受管安装")
        if exists(link) and (not link.is_dir() or link.resolve() != data):
            raise ValueError("数据目录与已有安装不符")
    if (exists(current) or (data.exists() and any(data.iterdir()) and not exists(marker))) and not all(
            (data / k).is_dir() for k in ("models", "output")):
        raise ValueError("请指定空数据目录或含 models 和 output 的原数据目录")
    for k in ("models", "output", "input", "user", "temp"):
        child = data / k
        if exists(child) and (not child.is_dir() or not os.access(child, os.W_OK | os.X_OK)):
            raise ValueError("数据子目录不可用 · " + k)

    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    data.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not exists(link):
        link.symlink_to(data)
    if not exists(marker):
        with tempfile.NamedTemporaryFile("w", dir=root, delete=False) as f:
            json.dump([str(root), str(data)], f)
        os.replace(f.name, marker)
    entry.parent.mkdir(parents=True, exist_ok=True)
    if not exists(entry):
        entry.symlink_to(root)
    return root


if __name__ == "__main__":
    try:
        home = Path.home().resolve()
        fd = os.open(home, os.O_RDONLY)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        print(configure(home, sys.argv[1:]))
    except (ValueError, OSError, RuntimeError) as exc:
        sys.exit("Linux 路径 · " + str(exc))
