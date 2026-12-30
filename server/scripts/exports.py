"""Cache stable exports. Open each path component relative to a verified directory."""
import hashlib
import re
import tempfile
import json
import bisect
import fcntl
import os
import stat
import threading
import time
from contextlib import contextmanager
from pathlib import Path

EXT = set("mp4 mov webm mkv png jpg jpeg webp gif wav flac m4a aac mp3 ogg".split())
DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


def validate(rel):
    parts = rel.split("/")
    if (any(p in ("", ".", "..") for p in parts) or "\\" in rel or "\x00" in rel
            or Path(rel).suffix[1:].lower() not in EXT):
        raise ValueError("无效素材路径")
    rel.encode("utf8")
    return parts


@contextmanager
def open_media(root, rel):
    *dirs, name = validate(rel)
    parent = os.open(root, DIR)
    try:
        for part in dirs:
            child = os.open(part, DIR, dir_fd=parent)
            os.close(parent)
            parent = child
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    finally:
        os.close(parent)
    with os.fdopen(fd, "rb") as stream:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
            raise ValueError("仅支持普通文件")
        yield stream, st


def version(st):
    return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def no_writer(stream):
    # Linux refuses a read lease if any process has the file open for writing.
    try:
        fcntl.fcntl(stream, fcntl.F_SETLEASE, fcntl.F_RDLCK)
        fcntl.fcntl(stream, fcntl.F_SETLEASE, fcntl.F_UNLCK)
        return True
    except OSError:
        return False


class Exports:
    def __init__(self, root, quiet):
        self.root, self.quiet = root, quiet
        self.revision = 0
        self.rows = {}
        self.paths = []
        self.lock = threading.RLock()

    def scan(self):
        with self.lock: revision=self.revision
        now = time.monotonic()
        idle = self.quiet()
        rows = {}
        for base, _, files in os.walk(self.root, followlinks=False):
            for name in files:
                rel = (Path(base) / name).relative_to(self.root).as_posix()
                try:
                    with open_media(self.root, rel) as (stream, st):
                        key = version(st)
                        port = rel.split("/", 1)[0]
                        safe = idle.get(port, all(idle.values())) and st.st_size > 0 and no_writer(stream)
                        old = self.rows.get(rel)
                        first = None
                        if safe:
                            first = old[1] if old and old[0] == key and old[1] is not None else now
                        rows[rel] = (key, first, dict(rel=rel, bytes=st.st_size,
                            mtime_ns=str(st.st_mtime_ns), ready=first is not None and now-first >= 30))
                except (ValueError, OSError):
                    continue
        with self.lock:
            if self.revision!=revision:return
            self.rows, self.paths = rows, sorted(rows)

    def trash(self, rel, size, mtime, expected_sha):
        """Remove only this stable video version. Keep a private recovery copy."""
        parts=validate(rel)
        if (parts[0] not in {"8188","8189","8190","8191"} or len(parts)<2
                or Path(rel).suffix.lower() not in {".mp4",".mov",".mkv",".webm"}
                or any(p.startswith(".") for p in parts)
                or type(size) is not int or not isinstance(mtime,str)
                or not isinstance(expected_sha,str)
                or (expected_sha and not re.fullmatch("[a-f0-9]{64}", expected_sha))):
            raise ValueError("仅可删除受管工作台导出的成片")
        if not self.quiet().get(parts[0]):
            raise ValueError("工作台正在生成，请稍后再试")
        with self.verified(rel) as (stream,row):
            initial=version(os.fstat(stream.fileno()))
            if row["bytes"]!=size or row["mtime_ns"]!=mtime:
                raise ValueError("成片已变化，请刷新")
            if expected_sha:
                h=hashlib.sha256()
                for chunk in iter(lambda:stream.read(4*1024*1024),b""):
                    h.update(chunk)
                if h.hexdigest()!=expected_sha:
                    raise ValueError("两端文件内容不同，已保留原件")
            trash=self.root.parent/".filmstudio-trash"
            trash.mkdir(mode=0o700,exist_ok=True)
            if trash.is_symlink():raise ValueError("回收目录无效")
            parent=os.open(self.root,DIR)
            try:
                for part in parts[:-1]:
                    child=os.open(part,DIR,dir_fd=parent)
                    os.close(parent)
                    parent=child
                name=parts[-1]
                with self.lock:
                    key=self.rows.get(rel)
                    if (not key or key[0]!=initial or not key[2]["ready"] or not no_writer(stream)
                            or version(os.stat(name,dir_fd=parent,follow_symlinks=False))!=initial):
                        raise ValueError("文件有改动或正在写入")
                    batch=Path(tempfile.mkdtemp(dir=trash,prefix=time.strftime("%Y%m%d-%H%M%S-")))
                    (batch/"original.json").write_text(json.dumps(row,ensure_ascii=False))
                    os.rename(name,batch/name,src_dir_fd=parent)
                    if version(os.stat(batch/name,follow_symlinks=False))[:4]!=initial[:4]:
                        raise ValueError("文件已被替换，请核对服务器回收目录 "+batch.name)
                    self.revision+=1
                    self.rows.pop(rel,None)
                    self.paths=sorted(self.rows)
                    return batch.name
            finally:
                os.close(parent)

    def page(self, limit, cursor):
        if not 1 <= limit <= 500:
            raise ValueError("limit 应为 1–500")
        if cursor:
            validate(cursor)
        with self.lock:
            start = bisect.bisect_right(self.paths, cursor)
            batch = self.paths[start:start+limit]
            return dict(items=[self.rows[p][2] for p in batch],
                        next_cursor=batch[-1] if start+limit < len(self.paths) else None)

    def recent(self):
        with self.lock:
            rows = sorted(self.rows.values(), key=lambda r:r[0][3], reverse=True)
            return [dict(row, size_mb=round(row['bytes']/1048576, 2),
                         mtime=int(row['mtime_ns'])/1e9) for _, _, row in rows[:60]]

    @contextmanager
    def verified(self, rel):
        with open_media(self.root, rel) as (stream, st):
            record = self.rows.get(rel)
            if not record or record[0] != version(st) or not record[2]['ready'] or not no_writer(stream):
                raise ValueError("尚未完成或版本已变化")
            yield stream, record[2]
