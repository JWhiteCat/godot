"""Summarize one audited Win64 editor build, its receipts, disk usage, and real plugin mounts."""

import argparse
from collections import Counter, defaultdict
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import tempfile


EDITOR, WORKER = "LumenReferenceEditor", "ShaderCompileWorker"


def read_json(path):
    with path.open(encoding="utf-8-sig") as stream:
        return json.load(stream)


def mount_evidence(lines):
    first_lines = {}
    for number, line in enumerate(lines, 1):
        match = re.search(r"\bLogPluginManager:\s+(?:Log:\s+|Display:\s+)?Mounting (\S+) plugin (\S+)\s*$", line)
        if match:
            first_lines.setdefault(match[2], {"kind": match[1], "line": number})
    return first_lines


def plugin_comparison(expected, planned, built, mounted):
    known = [set(expected), set(planned), built, mounted]
    names = set.union(*(part for part in known if part is not None))
    return {name: dict(zip(("groom_required", "module_planned", "in_editor_build_receipt", "mounted_in_editor"),
                           [name in part if part is not None else None for part in known])) for name in sorted(names)}


def measure_tree(root):
    record = {"path": str(root), "present": root.is_dir(), "files": 0, "logical_bytes": 0, "errors": []}
    if not record["present"]:
        return record
    def error(exc):
        record["errors"].append(str(exc))
    for directory, children, files in os.walk(root, onerror=error, followlinks=False):
        base = Path(directory)
        children[:] = [child for child in children if not (base / child).is_symlink()
                       and not os.path.isjunction(base / child)]
        for name in files:
            item = base / name
            try:
                if not item.is_symlink():
                    record["logical_bytes"] += item.stat().st_size
                    record["files"] += 1
            except OSError as exc:
                error(exc)
    return record


def classify_product(path, kind, targets, plugin_paths):
    if kind in ("SymbolFile", "MapFile") or path.suffix.lower() in (".pdb", ".map"):
        return "symbols_and_maps"
    if kind not in ("Executable", "DynamicLibrary"):
        return "other_receipt_products"
    if "plugins" in [part.lower() for part in path.parts] or (kind == "DynamicLibrary" and path in plugin_paths):
        return "plugin_binaries"
    if targets == {WORKER}:
        return "worker_binaries"
    if WORKER in targets:
        return "shared_editor_worker_binaries"
    return "editor_and_project_binaries"


def inspect_receipt(path, target, build, expected_hash, products):
    receipt = read_json(path)
    if (receipt.get("TargetName"), receipt.get("Platform"), receipt.get("Configuration")) != (
            target, "Win64", "Development"):
        raise ValueError(f"wrong target in {path}")
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    if expected_hash and digest.lower() != expected_hash.lower():
        raise ValueError(f"receipt hash mismatch in {path}")
    for name in ("MajorVersion", "MinorVersion", "PatchVersion"):
        if receipt["Version"][name] != build["BuildVersion"][name]:
            raise ValueError(f"receipt version mismatch in {path}")
    engine = Path(build["EngineRoot"]) / "Engine"
    project = Path(build["Project"]).parent
    for item in receipt["BuildProducts"]:
        text = item["Path"].replace("$(EngineDir)", str(engine)).replace("$(ProjectDir)", str(project))
        product = Path(text)
        if not product.is_absolute() or "$(" in text:
            raise ValueError(f"unresolved build product in {path}: {text}")
        row = products.setdefault(product, {"targets": set(), "type": item["Type"]})
        row["targets"].add(target)
        if item["Type"] != row["type"]:
            raise ValueError(f"inconsistent product type for {product}")
    # The UE writer omits BuildPlugins when the target's list is empty.
    return {"path": str(path), "sha256": digest, "build_plugins": sorted(receipt.get("BuildPlugins", [])),
            "build_id": receipt["Version"].get("BuildId"), "launch": receipt.get("Launch"),
            "runtime_dependency_entries": len(receipt.get("RuntimeDependencies", []))}


def summarize_run(path):
    run = read_json(path / "run.json")
    summary = {k: run.get(k) for k in ("Mode", "Status", "StartedUtc", "FinishedUtc", "ElapsedSeconds",
                                       "ExitCode", "Compiler", "LlvmRoot", "Error")}
    summary["manifest"] = str(path / "run.json")
    summary["steps"] = [{k: step.get(k) for k in ("Name", "ExitCode", "ElapsedSeconds", "Log")} for step in run["Steps"]]
    interruption = path / "interruption.json"
    if run["Status"] == "Running" and interruption.is_file():
        summary["interruption"] = read_json(interruption)
        summary["Status"] = summary["interruption"]["state"]
    return summary


def report(args):
    audit = read_json(args.audit_dir / "run.json")
    build = read_json(args.build_dir / "run.json")
    if audit["Mode"] != "Audit" or build["Mode"] != "Build" or audit["Status"] != "Succeeded":
        raise ValueError("expected a completed Audit run and a Build run")
    for field in ("Project", "EngineRoot", "Compiler", "Platform", "Configuration", "BuildVersion", "LlvmRoot"):
        if audit.get(field) != build.get(field):
            raise ValueError(f"audit and build disagree on {field}")
    owner_file = args.audit_dir / "plugin-module-owners.json"
    owners = read_json(owner_file)
    engine = Path(build["EngineRoot"]) / "Engine"
    project = Path(build["Project"]).parent
    scope, plugin_paths = {}, set()
    intermediate_roots = {engine / "Intermediate", project / "Intermediate"}
    for name, target in owners["targets"].items():
        counts = {k: target[k] for k in ("module_count", "binary_count", "plugin_count", "plugin_module_count")}
        actions_file = args.audit_dir / f"{name}.outdated-actions.json"
        if actions_file.is_file():
            actions = read_json(actions_file)["Actions"]
            counts["outdated_actions_by_type_at_audit"] = dict(Counter(row["Type"] for row in actions))
        scope[name] = counts
        if name in (EDITOR, WORKER):
            for descriptor, plugin in target["plugins_by_descriptor"].items():
                intermediate_roots.add(Path(descriptor).parent / "Intermediate")
                for module in plugin["modules"].values():
                    plugin_paths.update(Path(binary) for binary in module["binaries"])
    products, receipts = {}, {}
    for target in (EDITOR, WORKER):
        receipt_path = args.build_dir / f"{target}.target"
        step = next((s for s in build["Steps"] if s["Name"] == f"{target}-build"), {})
        if receipt_path.is_file():
            receipts[target] = inspect_receipt(receipt_path, target, build, step.get("ReceiptSha256"), products)
    size_groups = defaultdict(lambda: {"logical_bytes": 0, "files": 0})
    inventory, missing_binaries = [], []
    for path, row in sorted(products.items()):
        group = classify_product(path, row["type"], row["targets"], plugin_paths)
        size = path.stat().st_size if path.is_file() else None
        inventory.append({"path": str(path), "type": row["type"], "targets": sorted(row["targets"]),
                          "group": group, "logical_bytes": size})
        if size is not None:
            size_groups[group]["files"] += 1
            size_groups[group]["logical_bytes"] += size
        elif row["type"] in ("Executable", "DynamicLibrary"):
            missing_binaries.append(str(path))

    validation, mounted = None, None
    if args.validation_dir:
        source = args.validation_dir / "summary.json"
        data = read_json(source)
        if Path(data["project"]) != Path(build["Project"]) or Path(data["engine"]) != engine:
            raise ValueError(f"validation belongs to a different project or engine: {source}")
        validation = {"summary": str(source), "passed": data["passed"],
                      "modes": {k: v.get("passed") for k, v in data["runs"].items()}}
        log_name = data["runs"].get("editor", {}).get("log")
        if log_name and Path(log_name).is_file():
            with Path(log_name).open(encoding="utf-8-sig", errors="replace") as stream:
                mounts = mount_evidence(stream)
            validation.update(editor_log=log_name, first_mount_log_lines=mounts)
            mounted = set(mounts)
    ref = owners["targets"][EDITOR]
    planned = {v["name"] for v in ref["plugins_by_descriptor"].values()}
    built = set(receipts[EDITOR]["build_plugins"]) if EDITOR in receipts else None
    expected = set(owners["groom_editor_closure"]["required_including_root"])
    runs = list(dict.fromkeys([*(p.resolve() for p in args.previous_build_dir), args.build_dir.resolve()]))
    times = [summarize_run(path) for path in runs]
    for path in runs[:-1]:
        old = read_json(path / "run.json")
        if old["Mode"] != "Build" or old["Project"] != build["Project"] or old["EngineRoot"] != build["EngineRoot"]:
            raise ValueError(f"previous build did not target this project/worktree: {path}")
    ddc = {engine / "DerivedDataCache", project / "DerivedDataCache", *(p.resolve() for p in args.ddc_dir)}
    intermediates = [measure_tree(p) for p in sorted(intermediate_roots)]
    return {
        "observed_utc": datetime.now(timezone.utc).isoformat(),
        "build_succeeded_with_binaries": build["Status"] == "Succeeded" and len(receipts) == 2 and not missing_binaries,
        "engine_commit": owners["engine_commit"], "project": build["Project"], "engine_root": build["EngineRoot"],
        "audit_invocation": summarize_run(args.audit_dir), "module_ownership_report": str(owner_file),
        "planned_target_scope": scope, "build_invocations": times,
        "sum_of_recorded_build_invocation_seconds": sum(r["ElapsedSeconds"] or 0 for r in times),
        "all_build_invocations_have_final_durations": all(r["ElapsedSeconds"] is not None for r in times),
        "receipt_products": {"groups": dict(size_groups), "missing_binaries": missing_binaries,
                             "unique_existing_product_bytes": sum(g["logical_bytes"] for g in size_groups.values()),
                             "files": inventory},
        "receipts": receipts, "validation": validation,
        "plugin_reconciliation": plugin_comparison(expected, planned, built, mounted),
        "disk_measurement": {
            "basis": "Current logical file lengths. Receipt union counts each path once. Trees are separate snapshots; shared caches and earlier build artifacts can be present.",
            "intermediates": intermediates,
            "observed_intermediate_logical_bytes": sum(t["logical_bytes"] for t in intermediates),
            "derived_data_cache": [measure_tree(p) for p in sorted(ddc)],
        },
    }


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--audit-dir", required=True, type=Path, help="matching successful UBT audit evidence directory")
    cli.add_argument("--build-dir", required=True, type=Path, help="selected build evidence containing copied .target files")
    cli.add_argument("--previous-build-dir", action="append", type=Path, default=[], help="earlier timed attempt (repeatable)")
    cli.add_argument("--validation-dir", type=Path, help="verify_editor.py output directory containing summary.json")
    cli.add_argument("--ddc-dir", action="append", type=Path, default=[], help="additional actual DDC/Zen data root (repeatable)")
    cli.add_argument("--output", type=Path, help="default: build evidence directory / build-report.json")
    args = cli.parse_args()
    data = report(args)
    output = args.output or args.build_dir / "build-report.json"
    handle, temporary = tempfile.mkstemp(dir=output.parent)
    tmp_path = Path(temporary)
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as tmp:
            json.dump(data, tmp, indent=2, ensure_ascii=False)
            tmp.write("\n")
        tmp_path.replace(output)
    finally:
        tmp_path.unlink(missing_ok=True)
    print(output.resolve())


if __name__ == "__main__":
    main()
