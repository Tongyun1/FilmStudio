"""Add data disk mappings without restarting ComfyUI."""
import json
import os
import shutil
import tempfile
from pathlib import Path

import yaml
from catalog import KINDS


def configure(path, root, backup):
    original = path.read_text()
    config = yaml.safe_load(original)
    mapping = config["data_disk_models"]
    if Path(mapping["base_path"]) != root or not root.is_dir():
        raise ValueError("Unexpected model root, check configuration")

    # Edit only this block, even if more plugin sections follow it.
    doc = yaml.compose(original, Loader=yaml.SafeLoader)
    blocks = [v for k, v in doc.value if k.value == "data_disk_models"]
    if len(blocks) != 1 or blocks[0].flow_style:
        raise ValueError("Expected one data_disk_models block")
    entries = blocks[0].value
    values = {k.value: v for k, v in entries}
    if len(values) != len(entries):
        raise ValueError("Duplicate model mapping")
    first = entries[0][0].start_mark
    indent = " " * first.column
    additions = []
    edits = []
    defaults = {k: k + "/" for k in KINDS}
    defaults["frame_interpolation"] = "interpolation_models/"
    for key, default in defaults.items():
        if key not in mapping:
            additions.append(f"{indent}{key}: {default}\n")
            mapping[key] = default
        elif key in ("frame_interpolation", "interpolation_models"):
            paths = mapping[key].splitlines()
            if not any(root / p == root / default for p in paths):
                # ComfyUI accepts several paths in a newline-separated string.
                value = values[key]
                mapping[key] = "\n".join(paths + [default])
                start, end = value.start_mark.index, value.end_mark.index
                replacement = json.dumps(mapping[key], ensure_ascii=False)
                if original[start:end].endswith("\n"):
                    replacement += "\n"
                edits.append((start, end, replacement))
    if additions:
        pos = first.index - first.column
        edits.append((pos, pos, "".join(additions)))
    updated = original
    for start, end, value in sorted(edits, reverse=True):
        updated = updated[:start] + value + updated[end:]
    if yaml.safe_load(updated) != config:
        raise ValueError("Mapping validation failed")
    for kind in KINDS:
        (root / kind).mkdir(mode=0o700, exist_ok=True)
    if not edits:
        return
    if not backup.exists():
        shutil.copy2(path, backup)
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as tmp:
        tmp.write(updated)
    try:
        if path.read_text() != original:
            raise ValueError("Configuration changed during setup")
        os.replace(tmp.name, path)
    finally:
        Path(tmp.name).unlink(missing_ok=True)


if __name__ == "__main__":
    os.umask(0o077)
    here = Path(__file__).resolve().parent
    configure(here.parent / "ComfyUI/extra_model_paths.yaml",
              (here.parent/"data").resolve()/"models", here / "extra_model_paths.yaml.before")
    print("Model mappings ready:", len(KINDS), "client categories + frame_interpolation")
