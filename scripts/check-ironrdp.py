"""Check declared sources and the entire resolved IronRDP stack without fetching it."""

import re
import tomllib
from pathlib import Path
from urllib.parse import quote

FORK = "https://github.com/sozercan/IronRDP"
BRANCH = "kafes/main"
LOCK_PREFIX = f"git+{FORK}?branch={quote(BRANCH, safe='')}#"


def ironrdp(name):
    return name == "ironrdp" or name.startswith("ironrdp-")


def read(path):
    with path.open("rb") as file:
        return tomllib.load(file)


def check_sources(path, table):
    for alias, spec in table.items():
        if isinstance(spec, str):
            spec = {}
        name = spec.get("package", alias)
        if not ironrdp(name):
            continue
        if spec.get("workspace") and not spec.keys() & {"git", "branch", "rev", "tag", "path"}:
            continue  # The workspace declaration is checked separately.
        if (
            spec.get("git") != FORK
            or spec.get("branch") != BRANCH
            or spec.keys() & {"rev", "tag", "path"}
        ):
            raise SystemExit(f"{path}: {name} must use {FORK} on {BRANCH}")


def check(root):
    manifest = root / "Cargo.toml"
    workspace = read(manifest)["workspace"]
    check_sources(manifest, workspace["dependencies"])
    manifests = {manifest}
    for member in workspace["members"]:
        manifests.update(root.glob(f"{member}/Cargo.toml"))
    for path in manifests:
        package = read(path)
        for section in (package, *package.get("target", {}).values()):
            for key in ("dependencies", "dev-dependencies", "build-dependencies"):
                check_sources(path, section.get(key, {}))

    sources = set()
    for package in read(root / "Cargo.lock")["package"]:
        if ironrdp(package["name"]):
            source = package.get("source", "")
            if not re.fullmatch(re.escape(LOCK_PREFIX) + "[0-9a-f]{40}", source):
                raise SystemExit(f"Cargo.lock: unexpected source for {package['name']}: {source}")
            sources.add(source)
    if len(sources) != 1:
        raise SystemExit("Cargo.lock: expected one shared IronRDP commit")


if __name__ == "__main__":
    check(Path(__file__).resolve().parents[1])
