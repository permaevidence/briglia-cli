#!/usr/bin/env python3
"""Check both platforms' planted-bug anchors without importing or running any runner.

Run with python3 scripts/break_anchor_scan.py. Exit 1 for stale anchors.
"""
import ast
from functools import lru_cache
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CHMOD = object()


def value(node, names):
    """Only the data expressions used in the mutation tables."""
    def read(n):
        return value(n, names)

    if isinstance(node, ast.Constant):
        return node.value
    if isinstance(node, ast.Dict):
        return ast.literal_eval(node)
    if isinstance(node, ast.Name):
        return names[node.id]
    if isinstance(node, (ast.List, ast.Tuple)):
        return [read(n) for n in node.elts]
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
        return read(node.left) + read(node.right)
    if isinstance(node, ast.IfExp) and isinstance(node.test, ast.Constant):
        return read(node.body if node.test.value else node.orelse)
    if isinstance(node, ast.GeneratorExp):
        gen, = node.generators
        return [value(node.elt, {**names, gen.target.id: item}) for item in read(gen.iter)]
    if isinstance(node, ast.Call):
        if isinstance(node.func, ast.Attribute) and node.func.attr == "replace":
            return read(node.func.value).replace(*map(read, node.args))
        if isinstance(node.func, ast.Name) and node.func.id in ("group", "str"):
            return read(node.args[0])  # witness commands, never executed
    raise ValueError(f"unsupported expression at line {node.lineno}: {ast.dump(node)[:100]}")


def table(path):
    names = {"CHMOD": CHMOD, "FIXTURES": "scripts/fixtures/codex-apply-patch"}
    for node in ast.parse(path.read_text(), filename=str(path)).body:
        if isinstance(node, ast.Assign):
            target, = node.targets
            if isinstance(target, ast.Tuple):
                items = value(node.value, names)
                assert len(items) == len(target.elts)
                names.update((key.id, item) for key, item in zip(target.elts, items))
            elif target.id not in {"ROOT", "BIN", "FIXTURES", "LINUX_JOBS", "PRIVATE_NAME", "LOGS",
                                   "RESTORE_RECORD", "MAC", "HOST", "CHMOD", "EXTRA"}:
                names[target.id] = value(node.value, names)
        elif isinstance(node, ast.AugAssign) and node.target.id == "BREAKS":
            names["BREAKS"].extend(value(node.value, names))
        elif isinstance(node, ast.If):
            # Include platform-specific BREAKS.append entries even on the other OS.
            for stmt in node.body:
                if isinstance(stmt, ast.Expr) and isinstance(stmt.value, ast.Call):
                    fun = stmt.value.func
                    if isinstance(fun, ast.Attribute) and isinstance(fun.value, ast.Name) and fun.value.id == "BREAKS":
                        assert fun.attr == "append"
                        names["BREAKS"].append(value(stmt.value.args[0], names))
    if "LINT_BREAK" in names:
        names["BREAKS"].append(names["LINT_BREAK"])
    return names["MUTATIONS"] if "MUTATIONS" in names else names["BREAKS"]


def edits(runner, row):
    if runner in {"macapps", "packs", "skills", "htmlpdf"}:
        return [(row[4], old, new) for old, new in row[5]]
    if isinstance(row[2], list):
        return row[2]  # multiple (file, old, new) triples
    if row[2] is None:
        return row[3]  # siwc_command_token
    index = 2
    if runner == "profile_isolation":
        index = 1
    elif runner in {"live_menu", "quicksetup", "python_autoinstall", "toolchain_pins"}:
        index = 3
    rel, old, new = row[index:index + 3]
    if isinstance(old, list):
        assert len(old) == len(new)
        return [(rel, a, b) for a, b in zip(old, new)]
    return [(rel, old, new)]


@lru_cache(None)
def source(path):
    return path.read_text(encoding="utf-8")


def main():
    runners = sorted(p for p in (ROOT / "scripts").glob("*_break_test.*") if p.suffix in {".py", ".mjs"})
    total = stale = 0
    for runner in runners:
        name = runner.name.split("_break_test.")[0]
        if runner.suffix == ".mjs":
            # There are no JS tables yet. Never silently omit a new format.
            print(f"{runner.name}: unrecognized runner format")
            stale += 1
            continue
        for row in table(runner):
            changed = {}
            for rel, old, new in edits(name, row):
                if rel.startswith("Host/"):
                    rel = "TelegramConcierge/CLI/PhoneLinkSelftest.swift"
                path = ROOT / rel
                # The vector suite also plants a file and changes a mode.
                # Check their prerequisites separately from text anchors.
                if old is CHMOD:
                    if path.is_dir():
                        continue
                    reason = "expected directory"
                elif old is None:
                    if not path.exists():
                        continue
                    reason = "expected absent"
                else:
                    total += 1
                    text = changed.get(rel, source(path)) if path.is_file() else ""
                    count = text.count(old)
                    if count == 1 and old != new:
                        changed[rel] = text.replace(old, new)
                        continue
                    reason = f"found {count}x {old[:80]!r}" if count != 1 else "no-op"
                print(f"{runner.name} {row[0].split()[0]} {rel}: {reason}")
                stale += 1
    print(f"{len(runners)} runners, {total} text anchors, {stale} stale")
    return int(stale != 0)


if __name__ == "__main__":
    raise SystemExit(main())
