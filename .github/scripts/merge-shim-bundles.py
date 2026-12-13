#!/usr/bin/env python3
import json
import shutil
import sys
from pathlib import Path

*sources, target = (Path(arg) for arg in sys.argv[1:])
shutil.rmtree(target, ignore_errors=True)
merged = None
for source in sources:
    info = json.loads((source / "info.json").read_text())
    artifact = next(iter(info["artifacts"].values()))
    shutil.copytree(source, target, dirs_exist_ok=True)
    if merged is None:
        merged = info
    else:
        next(iter(merged["artifacts"].values()))["variants"] += artifact["variants"]
(target / "info.json").write_text(json.dumps(merged, indent=2) + "\n")
