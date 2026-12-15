#!/usr/bin/env python3
"""Repackage the official Linux core archives as one local SE-0482 artifact."""

import hashlib
import io
import json
import os
from pathlib import Path
import tempfile
from urllib.request import urlopen
from zipfile import ZipFile, ZipInfo

CORE_VERSION = "0.5.5"
CORE_COMMIT = "06ed37dfc14d0c013533f5acfaf2cd05e4cb4316"
RELEASE = f"https://github.com/powersync-ja/powersync-sqlite-core/releases/download/v{CORE_VERSION}"
SOURCE = f"https://raw.githubusercontent.com/powersync-ja/powersync-sqlite-core/{CORE_COMMIT}"
HERE = Path(__file__).resolve().parent
BUNDLE = "PowerSyncLinuxCore.artifactbundle"

ARCHIVES = {
    "x86_64-unknown-linux-gnu": (
        "libpowersync_x64.linux.a",
        "feaa2653a4d89881b5fd370318564b1d6bf4a9757abbf9e07b9b0f45c7ae557b",
    ),
    "aarch64-unknown-linux-gnu": (
        "libpowersync_aarch64.linux.a",
        "3229a7c4efd9ea53e9f9c60729d580ac0140d1a0292abbfe1fb0f89c7d005cef",
    ),
}


def verify(data, expected_sha, name):
    actual_sha = hashlib.sha256(data).hexdigest()
    if actual_sha != expected_sha:
        raise ValueError(f"{name}: expected SHA-256 {expected_sha}, got {actual_sha}")
    return data


def download(url, expected_sha):
    with urlopen(url, timeout=60) as response:
        return verify(response.read(), expected_sha, url)


def bundle_files():
    release_zip = download(
        f"{RELEASE}/static_libs.zip",
        "f28c7dc641ac13a6085918a885e545b84dd1ecd013fa8d45ae41026070fe0c0f",
    )
    files = {
        "LICENSE": download(
            f"{SOURCE}/LICENSE",
            "809fa1ed21450f59827d1e9aec720bbc4b687434fa22283c6cb5dd82a47ab9c0",
        ),
        "NOTICE": download(
            f"{SOURCE}/NOTICE",
            "028e51bfcfd35acea0dac4598d9d83af3234d9a0e29d0c057c979e7e3e2c284c",
        ),
        "bom.json": download(
            f"{RELEASE}/bom.json",
            "40a1fc8fcc83f060253c634f7083f5e16ccf1da48e601c63e47aa100445d552c",
        ),
        "include/module.modulemap": (HERE / "include/module.modulemap").read_bytes(),
        "include/powersync.h": (HERE / "include/powersync.h").read_bytes(),
    }

    variants = []
    with ZipFile(io.BytesIO(release_zip)) as upstream:
        for triple, (name, sha) in ARCHIVES.items():
            path = f"{triple}/{name}"
            files[path] = verify(upstream.read(name), sha, name)
            variants.append({
                "path": path,
                "supportedTriples": [triple],
                "staticLibraryMetadata": {
                    "headerPaths": ["include"],
                    "moduleMapPath": "include/module.modulemap",
                },
            })

    manifest = {
        "schemaVersion": "1.0",
        "artifacts": {
            "PowerSyncLinuxCore": {
                "version": CORE_VERSION,
                "type": "staticLibrary",
                "variants": variants,
            },
        },
    }
    files["info.json"] = (json.dumps(manifest, indent=2) + "\n").encode()
    return files


def main():
    files = bundle_files()
    output = HERE / ".build" / f"{BUNDLE}.zip"
    output.parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        staged = Path(temp) / output.name
        with ZipFile(staged, "w") as archive:
            for name, data in sorted(files.items()):
                archive.writestr(ZipInfo(f"{BUNDLE}/{name}"), data)
        os.replace(staged, output)
    print(f"{hashlib.sha256(output.read_bytes()).hexdigest()}  {output}")


if __name__ == "__main__":
    main()
