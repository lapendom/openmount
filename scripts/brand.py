#!/usr/bin/env python3
"""Single-source-of-truth bridge between Brand.swift and the build.

Usage:
  brand.py value <constant>         print one Brand constant's value
  brand.py stamp <Info.plist path>  stamp CFBundleDisplayName, CFBundleName,
                                    CFBundleExecutable, and CFBundleIdentifier
                                    from Brand.swift into the plist

Parses the strict `static let <name> = <literal>` format in
Sources/OpenMountCore/Services/Brand.swift (that contract is asserted
by BrandTests.brandScriptParsesTheSameValuesSwiftSees). Exits non-zero
when a required constant is missing or unparsable: a loud failure is
always better than a mis-branded bundle.
"""
import plistlib
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
BRAND_SWIFT = REPO_ROOT / "Sources" / "OpenMountCore" / "Services" / "Brand.swift"

STAMP_KEYS = {
    "CFBundleDisplayName": "appName",
    "CFBundleName": "appName",
    "CFBundleExecutable": "appName",
    "CFBundleIdentifier": "bundleIdentifier",
}


def constants() -> dict:
    text = BRAND_SWIFT.read_text(encoding="utf-8")
    out: dict = {}
    for match in re.finditer(r'static let (\w+) = "([^"]*)"', text):
        out[match.group(1)] = match.group(2)
    for match in re.finditer(r"static let (\w+) = (\d+)", text):
        out[match.group(1)] = int(match.group(2))
    return out


def require(constants: dict, name: str):
    if name not in constants:
        sys.exit(f"brand.py: Brand.swift has no parsable constant {name!r}")
    return constants[name]


def main() -> None:
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    command, target = sys.argv[1], sys.argv[2]
    values = constants()

    if command == "value":
        print(require(values, target))
    elif command == "stamp":
        plist_path = Path(target)
        with plist_path.open("rb") as handle:
            plist = plistlib.load(handle)
        for key, constant in STAMP_KEYS.items():
            plist[key] = require(values, constant)
        with plist_path.open("wb") as handle:
            plistlib.dump(plist, handle)
    else:
        sys.exit(f"brand.py: unknown command {command!r}")


if __name__ == "__main__":
    main()
