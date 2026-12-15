#!/usr/bin/env python3
"""Repackage the official Linux core archives as one local SE-0482 artifact."""

import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import tarfile
import tempfile
from urllib.request import urlopen
from zipfile import ZipFile, ZipInfo

CORE_VERSION = "0.5.5"
CORE_COMMIT = "06ed37dfc14d0c013533f5acfaf2cd05e4cb4316"
RELEASE = f"https://github.com/powersync-ja/powersync-sqlite-core/releases/download/v{CORE_VERSION}"
SOURCE = f"https://raw.githubusercontent.com/powersync-ja/powersync-sqlite-core/{CORE_COMMIT}"
HERE = Path(__file__).resolve().parent
BUNDLE = "PowerSyncLinuxCore.artifactbundle"
LEADING_COMMENTS = re.compile(rb"(?:\s+|//[^\r\n]*|/\*.*?\*/)+", re.DOTALL)
NOTICE_MARKER = re.compile(rb"copyright|spdx-license|/\* origin:", re.IGNORECASE)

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


def source_notices(archive, root, source_trees):
    """Keep verbatim leading attribution comments with their source paths."""
    notices = {}
    for member in archive.getmembers():
        relative = member.name.removeprefix(root)
        if not member.isfile() or not relative.endswith(".rs") or not relative.startswith(source_trees):
            continue
        header = LEADING_COMMENTS.match(archive.extractfile(member).read())
        if header and NOTICE_MARKER.search(header[0]):
            notices[relative] = header[0]
    return b"".join(
        f"--- {path} ---\n".encode() + header + b"\n\n"
        for path, header in sorted(notices.items())
    )


def crate_notices(crates):
    files = {}
    for package, (sha, notice_paths) in crates.items():
        name, version = package.split("@")
        root = f"{name}-{version}/"
        data = download(f"https://static.crates.io/crates/{name}/{name}-{version}.crate", sha)
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
            for path in notice_paths:
                files[f"licenses/crates/{root}{path}"] = archive.extractfile(root + path).read()
            notices = source_notices(archive, root, ("src/",))
            if notices:
                files[f"licenses/crates/{root}source-notices.txt"] = notices
    return files


def rust_notices(source):
    data = download(source["url"], source["sha256"])
    prefix = "rust-src-nightly/"
    library_root = prefix + "rust-src/lib/rustlib/src/rust/"
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:xz") as archive:
        commit = archive.extractfile(prefix + "git-commit-hash").read().decode().strip()
        if commit != source["commit"]:
            raise ValueError(f"Unexpected rust-src commit: {commit}")
        files = {}
        for path in source["noticeFiles"]:
            root = library_root if path.startswith("library/") else prefix
            files[f"licenses/rust/{path}"] = archive.extractfile(root + path).read()
        files["licenses/rust/source-notices.txt"] = source_notices(
            archive, library_root, tuple(source["noticeSourceTrees"])
        )
    return files


def third_party_notices(sbom):
    manifest = (HERE / "notice-sources.json").read_bytes()
    sources = json.loads(manifest)
    runtime = sources["runtimeCrates"]
    registry_components = {
        f"{component['name']}@{component['version']}"
        for component in json.loads(sbom)["components"]
        if component["purl"].startswith("pkg:cargo/") and component["name"] != "powersync_sqlite_nostd"
    }
    if registry_components != set(runtime):
        raise ValueError(f"Runtime notice inventory disagrees with SBOM: {registry_components ^ set(runtime)}")
    files = {
        "THIRD-PARTY-NOTICES.md": (HERE / "THIRD-PARTY-NOTICES.md").read_bytes(),
        "licenses/sources.json": manifest,
    }
    files.update(crate_notices(runtime | sources["codeGenerators"]))
    files.update(rust_notices(sources["rustSource"]))
    for path, (url, sha) in sources["individualFiles"].items():
        files[f"licenses/{path}"] = download(url, sha)
    return files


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
    files.update(third_party_notices(files["bom.json"]))
    return files


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--output",
        type=Path,
        default=HERE.parents[1] / ".build" / f"{BUNDLE}.zip",
        help="destination ZIP (default: the SDK checkout's .build directory)",
    )
    output = parser.parse_args().output
    files = bundle_files()
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        staged = Path(temp) / output.name
        with ZipFile(staged, "w") as archive:
            for name, data in sorted(files.items()):
                archive.writestr(ZipInfo(f"{BUNDLE}/{name}"), data)
        os.replace(staged, output)
    print(f"{hashlib.sha256(output.read_bytes()).hexdigest()}  {output}")


if __name__ == "__main__":
    main()
