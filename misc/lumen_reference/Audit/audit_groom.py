"""Report Win64 Development Editor plugin descriptor dependencies for Groom."""

import argparse
from collections import defaultdict, deque
import json
from pathlib import Path
import re
import subprocess


def read_json(path):
    raw = path.read_text(encoding="utf-8-sig")
    # UE accepts trailing commas. Keep quoted text intact, including escaped quotes.
    raw = re.sub(r'"(?:\\.|[^"\\])*"|,(?=\s*[}\]])',
                 lambda token: "" if token[0] == "," else token[0], raw)
    return json.loads(raw)


def git(root, *args):
    return subprocess.check_output(["git", "-C", str(root), *args], encoding="utf-8")


def active(reference):
    if not reference["Enabled"]:
        return False
    for prefix, legacy, value in (
        ("Platform", "Platforms", "Win64"),
        ("Target", "Targets", "Editor"),
        ("TargetConfiguration", "TargetConfigurations", "Development"),
    ):
        allow = reference.get(prefix + "AllowList", reference.get("Whitelist" + legacy, []))
        deny = reference.get(prefix + "DenyList", reference.get("Blacklist" + legacy, []))
        explicit = prefix == "Platform" and reference.get("HasExplicitPlatforms", False)
        if ((explicit or allow) and value not in allow) or value in deny:
            return False
    # UBT defaults bIncludePluginsForTargetPlatforms to true on Editor targets.
    return True


def inspect_descriptors(root):
    paths = git(root, "ls-files", "--cached", "--others", "--exclude-standard", "--",
                "Engine/Plugins/**/*.uplugin", "Engine/Platforms/**/*.uplugin").splitlines()
    catalog = defaultdict(list)
    for name in paths:
        catalog[Path(name).stem].append(name)

    queue = deque([("HairStrands", True)])
    strongest = {}
    records = {}
    while queue:
        name, required = queue.popleft()
        if name in strongest and (strongest[name] or not required):
            continue
        strongest[name] = required
        if len(catalog[name]) != 1:
            raise ValueError(f"{name}: expected one descriptor, found {catalog[name]}. Reconcile with UBT.")
        path = catalog[name][0]
        descriptor = read_json(root / path)
        links = descriptor.get("Plugins", [])
        records[name] = {"source": path, "references": links}
        for ref in links:
            if active(ref):
                queue.append((ref["Name"], required and not ref.get("Optional", False)))

    extensions = sorted(path for name in records
                        for key in (name + "_Win64", name + "_Windows")
                        for path in catalog.get(key, []))
    if extensions:
        raise ValueError(f"Win64 extensions require UBT merge validation: {extensions}")
    return {
        "scope": "HairStrands descriptor graph; Win64 Development Editor; static, no build",
        "engine_commit": git(root, "rev-parse", "HEAD").strip(),
        "engine_version": read_json(root / "Engine/Build/Build.version"),
        "required_including_root": sorted(name for name in strongest if strongest[name]),
        "optional_only": sorted(name for name in strongest if not strongest[name]),
        "descriptors": dict(sorted(records.items())),
    }


def compare_receipt(report, path):
    receipt = read_json(path)
    for key, value in (("Platform", "Win64"), ("Configuration", "Development"),
                       ("TargetType", "Editor"), ("TargetName", "LumenReferenceEditor")):
        if receipt.get(key) != value:
            raise ValueError(f"{path}: expected {key}={value}, got {receipt.get(key)!r}")
    if "BuildPlugins" not in receipt:
        raise ValueError(f"{path}: no BuildPlugins field")
    expected = set(report["required_including_root"])
    built = set(receipt["BuildPlugins"])
    return {
        "target": receipt["TargetName"],
        "source": str(path),
        "missing_required_in_build_plugins": sorted(expected - built),
        "additional_build_plugins_to_classify": sorted(built - expected),
        "explicit_target_plugin_overrides": receipt.get("Plugins", []),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", type=Path, help="Unreal Engine Git checkout")
    parser.add_argument("--output", type=Path, help="UTF-8 JSON destination (default stdout)")
    parser.add_argument("--receipt", type=Path, help="Optional UBT .target file from the reference editor build")
    args = parser.parse_args()
    report = inspect_descriptors(args.engine)
    if args.receipt:
        report["receipt_comparison"] = compare_receipt(report, args.receipt)
    result = json.dumps(report, indent=2, ensure_ascii=False)
    if args.output:
        args.output.write_text(result + "\n", encoding="utf-8")
    else:
        print(result)


if __name__ == "__main__":
    main()
