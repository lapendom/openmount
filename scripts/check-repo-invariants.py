#!/usr/bin/env python3
"""Repository invariant checks wired into scripts/test.sh.

Three fast, deterministic guards against silent drift:
1. Source-file registration parity across scripts/build.sh, scripts/test.sh,
   and scripts/e2e.sh (every Swift file on disk is registered; no stale paths).
2. Plain-ASCII punctuation across tracked text files (no em-dash, en-dash,
   or section sign, per AGENTS.md section 3).
3. Pure-OSS stance in Sources/ (no StoreKit, SKProduct, InAppPurchase, or
   AppStore identifiers, per AGENTS.md section 3).

Usage:
  python3 scripts/check-repo-invariants.py
  python3 scripts/check-repo-invariants.py --self-test
"""
from __future__ import annotations

import re
import subprocess
import sys
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

# Defined strictly via escape literals so this script itself stays pure ASCII.
FORBIDDEN_PUNCTUATION = {
    "\u2014": ("em-dash", "U+2014"),
    "\u2013": ("en-dash", "U+2013"),
    "\u00a7": ("section-sign", "U+00A7"),
}

PURE_OSS_PATTERN = re.compile(r"\b(StoreKit|SKProduct|InAppPurchase|AppStore)\b")


def parse_bash_array(script_path: Path, array_name: str) -> tuple[list[str], list[str]]:
    """Extract string entries from a top-level bash `NAME=( ... )` array."""
    errors: list[str] = []
    if not script_path.is_file():
        return [], [f"missing script: {script_path}"]

    lines = script_path.read_text(encoding="utf-8").splitlines()
    start_re = re.compile(rf"^\s*{re.escape(array_name)}=\(\s*(?:#.*)?$")
    in_array = False
    found = False
    entries: list[str] = []
    seen: set[str] = set()

    for lineno, raw in enumerate(lines, 1):
        if not in_array:
            if start_re.match(raw):
                in_array = True
                found = True
            continue
        stripped = raw.split("#", 1)[0].strip()
        if not stripped:
            continue
        if stripped == ")":
            in_array = False
            break
        for token in stripped.split():
            cleaned = token.strip("\"'")
            if cleaned in seen:
                errors.append(
                    f"{script_path.name}:{lineno}: duplicate entry in {array_name}: {cleaned}"
                )
            else:
                seen.add(cleaned)
                entries.append(cleaned)

    if not found:
        errors.append(f"{script_path.name}: array {array_name}=( not found")
    elif in_array:
        errors.append(f"{script_path.name}: unterminated array {array_name}=(")
    return entries, errors


def list_swift_files(root: Path, rel_dir: str) -> list[str]:
    base = root / rel_dir
    if not base.is_dir():
        return []
    return sorted(p.relative_to(root).as_posix() for p in base.rglob("*.swift"))


def check_source_registration(root: Path) -> tuple[list[str], dict[str, int]]:
    errors: list[str] = []
    core_disk = list_swift_files(root, "Sources/OpenMountCore")
    app_disk = list_swift_files(root, "Sources/OpenMount")
    ext_disk = list_swift_files(root, "Sources/OpenMountFinderSync")
    test_disk = list_swift_files(root, "Tests/OpenMountTests")
    runner_disk = list_swift_files(root, "scripts/test-runner")

    build_sources, errs = parse_bash_array(root / "scripts/build.sh", "SOURCES")
    errors.extend(errs)
    test_core, errs = parse_bash_array(root / "scripts/test.sh", "CORE_SOURCES")
    errors.extend(errs)
    test_files, errs = parse_bash_array(root / "scripts/test.sh", "TEST_SOURCES")
    errors.extend(errs)
    e2e_core, errs = parse_bash_array(root / "scripts/e2e.sh", "CORE_SOURCES")
    errors.extend(errs)

    all_arrays = [
        ("scripts/build.sh:SOURCES", build_sources),
        ("scripts/test.sh:CORE_SOURCES", test_core),
        ("scripts/test.sh:TEST_SOURCES", test_files),
        ("scripts/e2e.sh:CORE_SOURCES", e2e_core),
    ]
    for label, entries in all_arrays:
        for rel in entries:
            if not (root / rel).is_file():
                errors.append(f"{label}: listed file does not exist on disk: {rel}")

    core_set = set(core_disk)
    app_set = set(app_disk)
    ext_set = set(ext_disk)
    test_set = set(test_disk)

    expected_build = core_set | app_set
    for rel in sorted(expected_build - set(build_sources)):
        errors.append(f"scripts/build.sh:SOURCES missing file: {rel}")
    for rel in sorted(set(build_sources) - expected_build):
        errors.append(f"scripts/build.sh:SOURCES has unexpected path: {rel}")

    # The FinderSync extension source compiles into the single-module
    # test binary (its runtime wiring is coverage-gated) but never into
    # the app executable: the appex binary has its own build script.
    for label, entries, allowed in [
        ("scripts/test.sh:CORE_SOURCES", test_core, core_set | ext_set),
        ("scripts/e2e.sh:CORE_SOURCES", e2e_core, core_set),
    ]:
        for rel in sorted(allowed - set(entries)):
            errors.append(f"{label} missing file: {rel}")
        for rel in sorted(set(entries) - allowed):
            errors.append(f"{label} has unexpected path: {rel}")

    expected_test = test_set | set(runner_disk)
    for rel in sorted(expected_test - set(test_files)):
        errors.append(f"scripts/test.sh:TEST_SOURCES missing file: {rel}")
    for rel in sorted(set(test_files) - expected_test):
        errors.append(f"scripts/test.sh:TEST_SOURCES has unexpected path: {rel}")

    counts = {
        "core": len(core_disk),
        "app": len(app_disk),
        "test": len(test_disk),
    }
    return errors, counts


def iter_tracked_files(root: Path) -> tuple[list[Path], list[str]]:
    if (root / ".git").exists():
        proc = subprocess.run(
            ["git", "-C", str(root), "ls-files", "-z"],
            capture_output=True,
            check=False,
        )
        if proc.returncode != 0:
            stderr = proc.stderr.decode("utf-8", errors="replace").strip()
            return [], [f"git ls-files failed (exit {proc.returncode}): {stderr}"]
        paths: list[Path] = []
        for raw in proc.stdout.split(b"\x00"):
            if not raw:
                continue
            paths.append(root / raw.decode("utf-8"))
        return paths, []

    paths = []
    for path in sorted(root.rglob("*")):
        rel_parts = path.relative_to(root).parts
        if any(part.startswith(".") for part in rel_parts):
            continue
        if path.is_file():
            paths.append(path)
    return paths, []


def check_plain_ascii_punctuation(root: Path) -> list[str]:
    files, errors = iter_tracked_files(root)
    if errors:
        return errors

    violations: list[str] = []
    for path in files:
        if not path.is_file():
            continue
        raw = path.read_bytes()
        if b"\x00" in raw:
            continue
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            continue
        rel = path.relative_to(root).as_posix()
        for lineno, line in enumerate(text.splitlines(), 1):
            for ch, (name, codepoint) in FORBIDDEN_PUNCTUATION.items():
                if ch in line:
                    violations.append(f"{rel}:{lineno}: forbidden {name} ({codepoint})")
    return violations


def check_pure_oss(root: Path) -> list[str]:
    sources_dir = root / "Sources"
    if not sources_dir.is_dir():
        return []
    violations: list[str] = []
    for path in sorted(sources_dir.rglob("*.swift")):
        rel = path.relative_to(root).as_posix()
        text = path.read_text(encoding="utf-8")
        for lineno, line in enumerate(text.splitlines(), 1):
            match = PURE_OSS_PATTERN.search(line)
            if match:
                violations.append(
                    f"{rel}:{lineno}: forbidden Pure-OSS identifier {match.group(1)!r}"
                )
    return violations


def run_all(root: Path) -> tuple[list[str], dict[str, int]]:
    reg_errors, counts = check_source_registration(root)
    punct_errors = check_plain_ascii_punctuation(root)
    oss_errors = check_pure_oss(root)
    counts["punctuation"] = len(punct_errors)
    counts["pure_oss"] = len(oss_errors)
    return reg_errors + punct_errors + oss_errors, counts


def write_synthetic_repo(root: Path) -> None:
    (root / "Sources/OpenMountCore").mkdir(parents=True)
    (root / "Sources/OpenMount").mkdir(parents=True)
    (root / "Tests/OpenMountTests").mkdir(parents=True)
    (root / "scripts/test-runner").mkdir(parents=True)

    (root / "Sources/OpenMountCore/A.swift").write_text("struct A {}\n", encoding="utf-8")
    (root / "Sources/OpenMount/App.swift").write_text("struct App {}\n", encoding="utf-8")
    (root / "Tests/OpenMountTests/ATests.swift").write_text("struct ATests {}\n", encoding="utf-8")
    (root / "scripts/test-runner/TestRunner.swift").write_text("@main struct Runner {}\n", encoding="utf-8")

    (root / "scripts/build.sh").write_text(
        "SOURCES=(\n"
        "  Sources/OpenMountCore/A.swift\n"
        "  Sources/OpenMount/App.swift\n"
        ")\n",
        encoding="utf-8",
    )
    (root / "scripts/test.sh").write_text(
        "CORE_SOURCES=(\n"
        "  Sources/OpenMountCore/A.swift\n"
        ")\n"
        "TEST_SOURCES=(\n"
        "  Tests/OpenMountTests/ATests.swift\n"
        "  scripts/test-runner/TestRunner.swift\n"
        ")\n",
        encoding="utf-8",
    )
    (root / "scripts/e2e.sh").write_text(
        "CORE_SOURCES=(\n"
        "  Sources/OpenMountCore/A.swift\n"
        ")\n",
        encoding="utf-8",
    )


def self_test() -> int:
    failures: list[str] = []

    def expect(name: str, condition: bool, detail: str = "") -> None:
        if not condition:
            failures.append(f"SELF-TEST FAIL ({name}): {detail}")

    # 1. clean-pass
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        write_synthetic_repo(root)
        errs, counts = run_all(root)
        expect("clean-pass", not errs and counts == {
            "core": 1, "app": 1, "test": 1, "punctuation": 0, "pure_oss": 0
        }, f"errs={errs} counts={counts}")

    # 2. unregistered-core-file
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        write_synthetic_repo(root)
        (root / "Sources/OpenMountCore/B.swift").write_text("struct B {}\n", encoding="utf-8")
        errs, _ = check_source_registration(root)
        joined = "\n".join(errs)
        expect(
            "unregistered-core-file",
            "scripts/build.sh:SOURCES missing file: Sources/OpenMountCore/B.swift" in joined
            and "scripts/test.sh:CORE_SOURCES missing file: Sources/OpenMountCore/B.swift" in joined
            and "scripts/e2e.sh:CORE_SOURCES missing file: Sources/OpenMountCore/B.swift" in joined,
            f"errs={errs}",
        )

    # 3. missing-listed-file
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        write_synthetic_repo(root)
        (root / "scripts/e2e.sh").write_text(
            "CORE_SOURCES=(\n"
            "  Sources/OpenMountCore/A.swift\n"
            "  Sources/OpenMountCore/Ghost.swift\n"
            ")\n",
            encoding="utf-8",
        )
        errs, _ = check_source_registration(root)
        expect(
            "missing-listed-file",
            any("Ghost.swift" in e and "does not exist" in e for e in errs),
            f"errs={errs}",
        )

    # 4. unregistered-app-file
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        write_synthetic_repo(root)
        (root / "Sources/OpenMount/Extra.swift").write_text("struct Extra {}\n", encoding="utf-8")
        errs, _ = check_source_registration(root)
        expect(
            "unregistered-app-file",
            any("scripts/build.sh:SOURCES missing file: Sources/OpenMount/Extra.swift" in e for e in errs),
            f"errs={errs}",
        )

    # 5. unregistered-test-file
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        write_synthetic_repo(root)
        (root / "Tests/OpenMountTests/BTests.swift").write_text("struct BTests {}\n", encoding="utf-8")
        errs, _ = check_source_registration(root)
        expect(
            "unregistered-test-file",
            any("scripts/test.sh:TEST_SOURCES missing file: Tests/OpenMountTests/BTests.swift" in e for e in errs),
            f"errs={errs}",
        )

    # 6. forbidden-punctuation (text flagged, binary ignored)
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        write_synthetic_repo(root)
        (root / "README.md").write_text(
            "a " + "\u2014" + " b\n"
            + "c " + "\u2013" + " d\n"
            + "e " + "\u00a7" + " 1\n",
            encoding="utf-8",
        )
        (root / "icon.bin").write_bytes(b"\x89PNG\x00" + "\u2014".encode("utf-8"))
        errs = check_plain_ascii_punctuation(root)
        joined = "\n".join(errs)
        expect(
            "forbidden-punctuation",
            len(errs) == 3
            and "README.md:1: forbidden em-dash (U+2014)" in joined
            and "README.md:2: forbidden en-dash (U+2013)" in joined
            and "README.md:3: forbidden section-sign (U+00A7)" in joined
            and "icon.bin" not in joined,
            f"errs={errs}",
        )

    # 7. pure-oss-violation
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        write_synthetic_repo(root)
        (root / "Sources/OpenMountCore/A.swift").write_text(
            "import StoreKit\nlet p: SKProduct? = nil\nlet iap = InAppPurchase()\nlet s = AppStore.self\n",
            encoding="utf-8",
        )
        errs = check_pure_oss(root)
        joined = "\n".join(errs)
        expect(
            "pure-oss-violation",
            len(errs) == 4
            and "StoreKit" in joined
            and "SKProduct" in joined
            and "InAppPurchase" in joined
            and "AppStore" in joined,
            f"errs={errs}",
        )

    # 8. script-self-ascii
    self_text = Path(__file__).read_text(encoding="utf-8")
    bad_self = [name for ch, (name, _) in FORBIDDEN_PUNCTUATION.items() if ch in self_text]
    expect("script-self-ascii", not bad_self, f"forbidden chars in script: {bad_self}")

    if failures:
        for f in failures:
            print(f, file=sys.stderr)
        return 1
    print("check-repo-invariants self-test: OK (8 cases)")
    return 0


def main() -> int:
    if len(sys.argv) == 2 and sys.argv[1] == "--self-test":
        return self_test()
    if len(sys.argv) != 1:
        print("usage: check-repo-invariants.py [--self-test]", file=sys.stderr)
        return 2

    errors, counts = run_all(REPO_ROOT)
    if errors:
        for err in errors:
            print(f"check-repo-invariants: FAIL - {err}", file=sys.stderr)
        return 1
    print(
        "check-repo-invariants: OK "
        f"({counts['core']} core, {counts['app']} app, {counts['test']} test, "
        f"{counts['punctuation']} punctuation, {counts['pure_oss']} pure-oss)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
