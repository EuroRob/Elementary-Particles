#!/usr/bin/env python3
"""Policy checks over the service particles (services/*/*/service.yaml). No credentials, no network.

    policy.py [IAC_ROOT]                 check; exit 1 on a violation that is not in the baseline
    policy.py [IAC_ROOT] --update-baseline   write today's violations as accepted debt

Rules
  backup-declared           tags.backup is set (an explicit "none" counts as declared)
  sensitive-data-backed-up  personal / sensitive data does not have backup none
  exposed-sensitive-auth    exposed + sensitive data: at least one interface declares `auth`
  iot-isolated              the IoT VLAN (vlan20) is never exposed and holds no personal data

A ratchet, not a wall: violations that exist today live in policy_baseline.yaml with a reason.
A NEW violation fails the run. A baseline entry that no longer applies also fails, so the debt
list only shrinks. Fix the service, then delete its baseline line.
"""
from __future__ import annotations

import sys
from pathlib import Path

import yaml

SENSITIVE = {"personal", "sensitive-personal", "sensitive", "restricted"}
NO_BACKUP = {"", "none", "false", "no"}
HERE = Path(__file__).resolve().parent
BASELINE = HERE / "policy_baseline.yaml"


def load_services(root: Path) -> dict[str, dict]:
    out = {}
    for f in sorted(root.glob("services/*/*/service.yaml")):
        data = yaml.safe_load(f.read_text()) or {}
        tags = data.get("tags") if isinstance(data.get("tags"), dict) else {}
        out[f"{f.parent.parent.name}/{f.parent.name}"] = {"data": data, "tags": tags}
    return out


def evaluate(services: dict[str, dict]) -> set[tuple[str, str]]:
    found: set[tuple[str, str]] = set()
    for name, s in services.items():
        t, d = s["tags"], s["data"]
        klass = str(t.get("data_classification", "")).lower()
        backup = str(t.get("backup", "")).strip().lower()
        exposed = str(t.get("expose", "")).lower() == "true"
        if "backup" not in t or backup == "":
            found.add(("backup-declared", name))
        if klass in SENSITIVE and backup in NO_BACKUP and "backup" in t:
            found.add(("sensitive-data-backed-up", name))
        if klass in SENSITIVE and "backup" not in t:
            found.add(("sensitive-data-backed-up", name))
        if exposed and klass in SENSITIVE:
            ifs = d.get("interfaces") if isinstance(d.get("interfaces"), list) else []
            if not any(isinstance(i, dict) and i.get("auth") for i in ifs):
                found.add(("exposed-sensitive-auth", name))
        if str(t.get("network", "")).lower() == "vlan20" and (exposed or klass in SENSITIVE):
            found.add(("iot-isolated", name))
    return found


def load_baseline() -> dict[str, dict[str, str]]:
    return (yaml.safe_load(BASELINE.read_text()) or {}) if BASELINE.exists() else {}


def main(argv: list[str]) -> int:
    update = "--update-baseline" in argv
    args = [a for a in argv if not a.startswith("--")]
    root = Path(args[0]) if args else HERE.parent.parent
    found = evaluate(load_services(root))
    if update:
        old = load_baseline()
        new: dict[str, dict[str, str]] = {}
        for rule, name in sorted(found):
            new.setdefault(rule, {})[name] = old.get(rule, {}).get(name, "existing when the policy was introduced")
        BASELINE.write_text("# Accepted policy debt. Fix the service, then delete its line. See policy.py.\n"
                            + yaml.safe_dump(new, sort_keys=True, width=100))
        print(f"baseline written: {len(found)} entries")
        return 0
    base = {(r, n) for r, names in load_baseline().items() for n in names}
    new_v, stale = sorted(found - base), sorted(base - found)
    for r, n in new_v:
        print(f"   VIOLATION {r}: {n}")
    for r, n in stale:
        print(f"   STALE baseline entry (fixed or removed, delete the line): {r}: {n}")
    print(f"   {len(found)} known, {len(found & base)} in baseline, {len(new_v)} new, {len(stale)} stale")
    return 1 if new_v or stale else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
