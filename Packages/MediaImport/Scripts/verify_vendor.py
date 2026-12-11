#!/usr/bin/env python3
"""Verify the vendored decoder sources: python3 -I Packages/MediaImport/Scripts/verify_vendor.py

Every file under the C targets must be in VendorManifest.json with its SHA-256: upstream files exactly as pinned,
generated files exactly as recorded. A file the manifest does not list fails too, so nothing joins the vendored
code unrecorded.
"""
import hashlib
import json
from pathlib import Path

root = Path(__file__).resolve().parents[1]
targets = [root / "Sources" / name for name in ("CLibVPX", "CDav1d", "CVorbis")]
manifest = json.loads((root / "VendorManifest.json").read_text())
listed = {}
for dependency in manifest["dependencies"]:
    for record in dependency["files"] + dependency["generatedFiles"]:
        listed[record["path"]] = record["sha256"]
failures = []
for path, digest in sorted(listed.items()):
    file = root / path
    if not file.is_file() or hashlib.sha256(file.read_bytes()).hexdigest() != digest:
        failures.append(f"{path}: missing or changed")
for target in targets:
    for file in sorted(target.rglob("*")):
        if file.is_file() and file.name != ".DS_Store" and str(file.relative_to(root)) not in listed:
            failures.append(f"{file.relative_to(root)}: not in VendorManifest.json")
if failures:
    raise SystemExit("Vendored source mismatch:\n" + "\n".join(failures))
names = ", ".join(f"{d['name']} {d['version']}" for d in manifest["dependencies"])
print(f"Verified {len(listed)} vendored and generated files: {names}.")
