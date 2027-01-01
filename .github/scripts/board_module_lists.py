#!/usr/bin/env python3
"""Resolve module lists from SM8550 common and per-device BoardConfig files.

Baseline modules.load.* files are read by stage_modules.py. This parser follows
BoardConfigCommon.mk then the corresponding device BoardConfig.mk additions,
including the common ST-NFC / non-ST-NFC branch. Unknown conditional or dynamic
module expressions fail closed instead of silently dropping required modules.
It deliberately parses only the module sections, not the entire Android build.
"""

import argparse
import json
from pathlib import Path
import re
import sys

MODULE_LISTS = {
    "BOARD_VENDOR_KERNEL_MODULES_LOAD": "vendor_dlkm",
    "BOARD_VENDOR_RAMDISK_KERNEL_MODULES_LOAD": "first_stage",
    "BOARD_VENDOR_RAMDISK_RECOVERY_KERNEL_MODULES_LOAD": "recovery",
    "BOOT_KERNEL_MODULES": "boot",
}
TARGETS = ("TARGET_KERNEL_EXT_MODULES", *MODULE_LISTS)
SELECTORS = {"TARGET_USES_ST_NFC"}
SAFE_ITEM = re.compile(r"^[A-Za-z0-9_./+-]+$")


def source_lines(text, label):
    continuation = ""
    for line_no, original in enumerate(text.splitlines(), 1):
        stripped = original.split("#", 1)[0].strip()
        if not stripped:
            continue
        line = (continuation + " " + stripped).strip()
        if line.endswith("\\"):
            continuation = line[:-1].rstrip()
            continue
        yield line_no, line
        continuation = ""
    if continuation:
        raise ValueError(f"{label}: unterminated continuation: {continuation}")


def parse_scope(text, label, start, end, selectors):
    result = {}
    conditions = []  # (selected_before_else, currently_in_else, has_else)
    for line_no, line in source_lines("\n".join(text.splitlines()[start:end]), label):
        cond = re.fullmatch(r"if(n?)eq\s*\(\$\(([A-Za-z0-9_]+)\)\s*,\s*([^)]+)\)", line)
        if cond:
            negated, variable, expected = cond.groups()
            if variable not in selectors or expected not in ("true", "false"):
                raise ValueError(f"{label}:{line_no}: unsupported condition: {line}")
            selected = selectors[variable] == expected
            if negated == "n":
                selected = not selected
            conditions.append((selected, False, False))
            continue
        if line == "else":
            if not conditions or conditions[-1][2]:
                raise ValueError(f"{label}:{line_no}: unmatched or duplicate else")
            selected, _, _ = conditions[-1]
            conditions[-1] = (selected, True, True)
            continue
        if line == "endif":
            if not conditions:
                raise ValueError(f"{label}:{line_no}: unmatched endif")
            conditions.pop()
            continue
        selected = all(selected if not in_else else not selected
                       for selected, in_else, _ in conditions)
        assignment = re.fullmatch(r"([A-Za-z0-9_]+)\s*(:=|\+=|\?=)\s*(.*)", line)
        if assignment:
            variable, operator, value = assignment.groups()
            if variable not in TARGETS:
                continue
            if not selected:
                continue
            if "$(shell cat " in value and variable in MODULE_LISTS:
                continue
            if "$(" in value:
                raise ValueError(f"{label}:{line_no}: dynamic {variable}: {value}")
            items = value.split()
            if not all(SAFE_ITEM.fullmatch(item) for item in items):
                raise ValueError(f"{label}:{line_no}: unsafe module item: {value}")
            result.setdefault(variable, []).extend(items)
    if conditions:
        raise ValueError(f"{label}: unclosed conditional in module scope")
    return result


def merge(base, additions):
    merged = {}
    for target in TARGETS:
        merged[target] = list(dict.fromkeys(base.get(target, []) + additions.get(target, [])))
    return merged


def resolve(common_path, device_path):
    common = common_path.read_text(encoding="utf-8").splitlines()
    device = device_path.read_text(encoding="utf-8").splitlines()
    try:
        common_start = common.index("# Kernel (modules)")
        common_end = common.index("# Partitions")
    except ValueError as exc:
        raise ValueError(f"{common_path}: missing expected module-scope markers") from exc
    selectors = {}
    for _, line in source_lines("\n".join(device), str(device_path)):
        assignment = re.fullmatch(r"([A-Za-z0-9_]+)\s*(:=|\+=|\?=)\s*(true|false)", line)
        if assignment and assignment.group(1) in SELECTORS:
            selectors[assignment.group(1)] = assignment.group(3)
    selectors.setdefault("TARGET_USES_ST_NFC", "false")
    common_result = parse_scope("\n".join(common), str(common_path), common_start,
                                common_end, selectors)

    try:
        device_start = device.index("# Kernel")
    except ValueError as exc:
        raise ValueError(f"{device_path}: missing '# Kernel' section") from exc
    device_end = len(device)
    for line_no in range(device_start + 1, len(device)):
        if device[line_no].startswith("# "):
            device_end = line_no
            break
    device_result = parse_scope("\n".join(device), str(device_path), device_start,
                                device_end, {})
    if not common_result.get("TARGET_KERNEL_EXT_MODULES"):
        raise ValueError("No external modules resolved")
    return merge(common_result, device_result)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--common", required=True, type=Path)
    parser.add_argument("--device", required=True, type=Path)
    parser.add_argument("--out-json", required=True, type=Path)
    args = parser.parse_args()
    resolved = resolve(args.common, args.device)
    output = {"ext_modules": resolved["TARGET_KERNEL_EXT_MODULES"]}
    for variable, filename in MODULE_LISTS.items():
        output[filename] = resolved[variable]
    args.out_json.parent.mkdir(parents=True, exist_ok=True)
    args.out_json.write_text(json.dumps(output, indent=2) + "\n", encoding="utf-8")
    for name, modules in output.items():
        print(f"{name}: {len(modules)} entries")
        print("  " + " ".join(modules))


if __name__ == "__main__":
    sys.exit(main())
