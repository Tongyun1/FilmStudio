"""Build the Linux payload from an explicit source list, never from a live server."""
from pathlib import Path
import gzip, io, sys, tarfile, hashlib
BASE=Path(__file__).resolve().parents[2]
def files():
    yield BASE/"VERSION","VERSION"
    yield BASE/"LICENSE","LICENSE"
    yield BASE/"server/deploy/install.py","install.py"
    yield BASE/"server/deploy/paths.py","paths.py"
    model_center=BASE/"server/model_center"
    for path in sorted(model_center.rglob("*")):
        if path.suffix in {".py",".js"} or path.name=="h3-lock.json":
            yield path,"model_center/"+path.relative_to(model_center).as_posix()
    for file in "build_wan22.py exports.py hardware.py panel.sh requirements.lock studio_panel.py wan22-lock.json".split():
        yield BASE/"server/scripts"/file,"scripts/"+file
    yield BASE/"tests/test_budget.py","tests/test_budget.py"
    for file in "test_center.py test_resources.py test_studio.py test_trash.py".split():
        yield BASE/"tests/linux"/file,"tests/linux/"+file
def package(path):
    with path.open("wb") as f, gzip.GzipFile(fileobj=f,mode="wb",filename="",mtime=0) as gz, tarfile.open(mode="w",fileobj=gz) as tar:
        for src,name in files():
            if src.is_symlink():raise ValueError(src)
            data=src.read_bytes()
            info=tarfile.TarInfo(name)
            info.size=len(data)
            info.mode=0o600
            tar.addfile(info,io.BytesIO(data))
    return hashlib.sha256(path.read_bytes()).hexdigest()
if __name__=="__main__":print(package(Path(sys.argv[1])))
