#!/usr/bin/env python3
"""Regenerate license texts from the exact registry archives in Cargo.lock."""
import hashlib
import io
import os
import sys
from pathlib import Path
import tarfile
import tomllib

FIRST_PARTY_GIT_PREFIXES = (
    "git+https://github.com/solpbc/spl-rust?",
    "git+https://github.com/solpbc/spl-rust#",
    "git+https://github.com/solpbc/SMILe?",
    "git+https://github.com/solpbc/SMILe#",
)
LICENSE_PREFIXES = ("LICENSE", "LICENCE", "COPYING", "COPYRIGHT", "NOTICE")


def is_first_party_git(source: str) -> bool:
    return source.startswith(FIRST_PARTY_GIT_PREFIXES)


def is_root_license_member(crate_prefix: str, member: tarfile.TarInfo) -> bool:
    if not member.isfile():
        return False
    if not member.name.startswith(crate_prefix):
        return False
    rel = member.name[len(crate_prefix):]
    if "/" in rel:
        return False
    upper = rel.upper()
    return any(upper.startswith(prefix) for prefix in LICENSE_PREFIXES)


def decode_notice_text(raw: bytes) -> str:
    try:
        return raw.decode("utf-8").strip()
    except UnicodeDecodeError:
        return raw.decode("latin-1").strip()


root = Path(__file__).resolve().parent
lock = (root / "Cargo.lock").read_bytes()
registry = Path(os.environ.get("CARGO_HOME", Path.home() / ".cargo")) / "registry/cache"
texts = ["Rust dependencies", "Cargo.lock SHA-256 " + hashlib.sha256(lock).hexdigest()]
for package in tomllib.loads(lock.decode())["package"]:
    source = package.get("source")
    if not source:
        continue
    if source.startswith("git+"):
        if is_first_party_git(source):
            continue
        raise ValueError(f"Unsupported git dependency in Cargo.lock: {package['name']} ({source})")
    name = package["name"] + "-" + package["version"]
    matches = sorted(registry.glob("*/" + name + ".crate"))
    if not matches:
        raise FileNotFoundError(f"Locked registry archive missing from cache: {name}.crate")
    archive = matches[0].read_bytes()
    if hashlib.sha256(archive).hexdigest() != package["checksum"]:
        raise ValueError("Unexpected registry archive for " + name)
    crate_prefix = name + "/"
    with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
        members = sorted(
            (m for m in tar.getmembers() if is_root_license_member(crate_prefix, m)),
            key=lambda m: m.name,
        )
        texts.append(name)
        if members:
            for member in members:
                extracted = tar.extractfile(member)
                if extracted is None:
                    continue
                body = decode_notice_text(extracted.read())
                if body:
                    texts.append(body)
        else:
            cargo_member = tar.extractfile(crate_prefix + "Cargo.toml")
            if cargo_member is None:
                raise ValueError(f"No root license file or Cargo.toml in locked archive: {name}")
            meta = tomllib.loads(decode_notice_text(cargo_member.read())).get("package", {})
            spdx = meta.get("license")
            if not spdx:
                raise ValueError(f"No root license file or package.license in locked archive: {name}")
            lines = [f"License: {spdx}"]
            if meta.get("authors"):
                lines.append("Authors: " + ", ".join(meta["authors"]))
            if meta.get("repository"):
                lines.append("Repository: " + str(meta["repository"]))
            texts.append("\n".join(lines))

destination = root / "notices/RustNotices.txt"
expected = ("\n\n".join(texts) + "\n").encode()
if sys.argv[1:] == ["--check"]:
    if destination.read_bytes() != expected:
        sys.exit("Regenerate Rust notices from the locked archives")
elif len(sys.argv) == 1:
    destination.parent.mkdir(exist_ok=True)
    destination.write_bytes(expected)
else:
    sys.exit("usage: notices.py [--check]")
