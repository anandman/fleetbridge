#!/usr/bin/env python3
"""Build a standalone collector archive from the canonical tracked source."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import zipfile

def package(output):
    root = Path(__file__).resolve().parents[1]
    source = (root / "collector/wokintosh_agent.py").read_bytes()
    match = re.search(rb"^COLLECTOR_VERSION = '(\d+\.\d+\.\d+)'$", source, re.M)
    if match is None:
        raise ValueError("Canonical collector has no valid version")
    version = match.group(1).decode()
    output.mkdir(parents=True, exist_ok=True)
    archive = output / ("fleetbridge-collectors-" + version + ".zip")
    with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as result:
        entries = [("wokintosh-agent", source, 0o755)]
        entries += [(name, (root / name).read_bytes(), 0o644)
                    for name in ("README.md", "LICENSE", "THIRD_PARTY_NOTICES.md", "docs/PROVIDERS.md")]
        for name, data, mode in entries:
            member = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            member.create_system = 3
            member.external_attr = (0o100000 | mode) << 16
            member.compress_type = zipfile.ZIP_DEFLATED
            result.writestr(member, data)
    manifest = {"format": "dev.commandore.collectors", "version": 1,
                "coreVersion": "0.3.12", "collectorVersion": version,
                "sha256": hashlib.sha256(source).hexdigest(),
                "archive": archive.name,
                "archiveSHA256": hashlib.sha256(archive.read_bytes()).hexdigest()}
    (output / "collector-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(archive)

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", nargs="?", type=Path, default=Path(__file__).resolve().parents[1] / "dist")
    package(parser.parse_args().output)
