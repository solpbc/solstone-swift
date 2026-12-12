#!/usr/bin/env python3
"""Regenerate license texts from the exact registry archives in Cargo.lock."""
import hashlib
import io
import os
from pathlib import Path
import tarfile
import tomllib

root = Path(__file__).resolve().parent
lock = (root / "Cargo.lock").read_bytes()
registry = Path(os.environ.get("CARGO_HOME", Path.home() / ".cargo")) / "registry/cache"
texts = ["Solstone mobile Rust dependencies", "Cargo.lock SHA-256 " + hashlib.sha256(lock).hexdigest()]
for package in tomllib.loads(lock.decode())["package"]:
    if "source" not in package:
        continue
    name = package["name"] + "-" + package["version"]
    archive = next(registry.glob("*/" + name + ".crate")).read_bytes()
    if hashlib.sha256(archive).hexdigest() != package["checksum"]:
        raise ValueError("Unexpected registry archive for " + name)
    with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
        texts.append(name)
        for path in ["LICENSE-MIT", "LICENSE-UNICODE"]:
            if path == "LICENSE-UNICODE" and name + "/" + path not in tar.getnames():
                continue
            texts.append(tar.extractfile(name + "/" + path).read().decode().strip())

(root / "notices").mkdir(exist_ok=True)
(root / "notices/RustNotices.txt").write_text("\n\n".join(texts) + "\n")
