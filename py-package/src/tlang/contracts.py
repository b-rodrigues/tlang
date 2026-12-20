"""Opt-in runtime contract verification hooks for opaque Python objects.

Produces ``evidence.json`` records matching T's canonical contract evidence
schema (``schema_version = "1.0"``) with ``authority = "runtime_verified"`` and
a ``trust`` block recording Python and package versions.
"""

from __future__ import annotations

import importlib.metadata
import json
import sys
from pathlib import Path
from typing import Any, Callable, Mapping, Sequence

VALID_POLICIES = ("strict", "soft", "warn", "assume")


def _package_versions(packages: Sequence[str] | None) -> dict[str, str]:
    versions: dict[str, str] = {}
    if not packages:
        return versions
    for pkg in packages:
        name = str(pkg)
        try:
            versions[name] = importlib.metadata.version(name)
        except importlib.metadata.PackageNotFoundError:
            versions[name] = "unknown"
        except Exception:
            versions[name] = "unknown"
    return versions


def _normalize_check_result(name: str, result: Any) -> dict[str, Any]:
    if isinstance(result, bool):
        return {
            "name": name,
            "passed": result,
            "message": f"Check `{name}` passed." if result else f"Check `{name}` failed.",
            "expected": None,
            "actual": None,
        }
    if isinstance(result, Mapping):
        passed = bool(result.get("passed", False))
        default_msg = f"Check `{name}` passed." if passed else f"Check `{name}` failed."
        msg = result.get("message", default_msg)
        expected = result.get("expected", None)
        actual = result.get("actual", None)
        return {
            "name": name,
            "passed": passed,
            "message": str(msg) if msg is not None else default_msg,
            "expected": None if expected is None else str(expected),
            "actual": None if actual is None else str(actual),
        }
    return {
        "name": name,
        "passed": False,
        "message": (
            f"Check `{name}` returned unsupported type `{type(result).__name__}`; "
            "expected bool or dict with `passed`."
        ),
        "expected": "bool or dict",
        "actual": type(result).__name__,
    }


def verify_object(
    obj: Any,
    checks: Mapping[str, Callable[[Any], Any]],
    *,
    node: str = "node",
    policy: str = "strict",
    packages: Sequence[str] | None = None,
    contract: Mapping[str, Any] | None = None,
) -> dict[str, Any]:
    """Run declarative check callables against an opaque Python object.

    Returns an evidence dictionary compatible with T's ``evidence.json`` schema.
    Uses ``authority = "runtime_verified"`` when checks run, and ``"assumed"``
    when ``policy == "assume"``.
    """
    if policy not in VALID_POLICIES:
        raise ValueError(
            f"Invalid policy `{policy}`. Valid policies: {', '.join(VALID_POLICIES)}."
        )
    if not isinstance(checks, Mapping):
        raise TypeError("`checks` must be a mapping from check name to callable.")

    trust = {
        "runtime": "Python",
        "runtime_version": ".".join(str(p) for p in sys.version_info[:3]),
        "packages": _package_versions(packages),
    }

    if policy == "assume":
        ver = {
            "status": "unverified",
            "authority": "assumed",
            "checks": [],
        }
        return {
            "schema_version": "1.0",
            "node": node,
            "policy": policy,
            "status": "unverified",
            "authority": "assumed",
            "trust": trust,
            "inputs": [],
            "output": {
                "contract": dict(contract) if contract is not None else None,
                "verification": ver,
            },
            "invariants": [],
        }

    entries: list[dict[str, Any]] = []
    for name, fn in checks.items():
        if not callable(fn):
            entries.append(
                {
                    "name": str(name),
                    "passed": False,
                    "message": f"Check `{name}` is not callable.",
                    "expected": "callable",
                    "actual": type(fn).__name__,
                }
            )
            continue
        try:
            res = fn(obj)
            entries.append(_normalize_check_result(str(name), res))
        except Exception as exc:
            entries.append(
                {
                    "name": str(name),
                    "passed": False,
                    "message": f"Check `{name}` raised {type(exc).__name__}: {exc}",
                    "expected": None,
                    "actual": type(exc).__name__,
                }
            )

    passed_all = all(e["passed"] for e in entries)
    status = "pass" if passed_all else "fail"
    authority = "runtime_verified" if entries else "assumed"
    if not entries:
        status = "unverified"

    ver = {
        "status": status,
        "authority": authority,
        "checks": entries,
    }
    return {
        "schema_version": "1.0",
        "node": node,
        "policy": policy,
        "status": status,
        "authority": authority,
        "trust": trust,
        "inputs": [],
        "output": {
            "contract": dict(contract) if contract is not None else None,
            "verification": ver,
        },
        "invariants": [],
    }


def write_evidence(evidence: Mapping[str, Any], path: str | Path) -> str:
    """Write a runtime contract evidence dictionary to deterministic JSON."""
    out = Path(path)
    out.write_text(json.dumps(dict(evidence), indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return str(out)


def read_evidence(path: str | Path) -> dict[str, Any]:
    """Load an evidence JSON file into a dictionary."""
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise ValueError(f"Evidence file `{path}` must contain a JSON object.")
    return data
