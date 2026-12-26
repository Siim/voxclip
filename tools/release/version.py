#!/usr/bin/env python3
"""Read and update the release version files without platform-only tools: the Mac app's Info.plist, the scene helper's
Info.plist (the same version and build, because the scene frames' cache key needs it) and the Windows build props."""

import argparse
import os
from pathlib import Path
import plistlib
import re
import stat
import sys
import tempfile
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
VERSION = re.compile(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-beta\.(?:0|[1-9][0-9]*))?")
SOURCE_EXTENSIONS = {".swift", ".cs", ".xaml", ".c", ".h", ".cpp", ".hpp", ".m", ".mm", ".fs", ".vb", ".rc"}
EXCLUDED_DIRECTORIES = {"tests", "test", "fixtures", "fixture", ".build", "bin", "obj", ".git"}
GENERATED_PATHS = {
    "apps/macos/Sources/VoxClip/Design/Tokens.swift",
    "apps/windows/src/VoxClip.WinUI/Themes/Tokens.xaml",
}
VERSION_TOKEN = re.compile(r"(?<![0-9A-Za-z.])" + VERSION.pattern + r"(?![0-9A-Za-z]|\.[0-9]|-beta)")
# The allow marker must be the line's trailing comment: its reason runs to the end of the line and holds no quote,
# so marker text inside a string literal never counts.
ALLOW_COMMENT = re.compile(r"(?://|/\*|<!--|')[ \t]*version-check: allow[ \t]+([^\"'\n]*?[^\"'\s])[ \t]*$")


def check_source_versions(root, version):
    failures = []
    for relative in ("apps/macos/Sources", "apps/windows/src"):
        for directory, directories, filenames in os.walk(root / relative):
            directories[:] = sorted(name for name in directories if name.casefold() not in EXCLUDED_DIRECTORIES)
            for name in sorted(filenames):
                path = Path(directory) / name
                if path.suffix.casefold() not in SOURCE_EXTENSIONS:
                    continue
                if re.search(r"\.(?:g(?:\.i)?|generated|designer)\.", name, re.IGNORECASE):
                    continue
                relative_path = path.relative_to(root).as_posix()
                if relative_path in GENERATED_PATHS:
                    continue
                text = path.read_text(encoding="utf-8-sig")
                for line_number, line in enumerate(text.splitlines(), 1):
                    if not any(token[0] == version for token in VERSION_TOKEN.finditer(line)):
                        continue
                    allowance = ALLOW_COMMENT.search(line)
                    before_marker = allowance is not None and all(
                        token.end() <= allowance.start() for token in VERSION_TOKEN.finditer(line) if token[0] == version)
                    if before_marker and allowance[1].strip().removesuffix("*/").removesuffix("-->").strip():
                        print(f"allowed release version {version}: {relative_path}:{line_number}: {line.strip()}")
                    else:
                        failures.append(f"{relative_path}:{line_number}")
    if failures:
        raise ValueError(f"production source hard-codes release version {version}: " + ", ".join(failures))


def require_version(value):
    if not isinstance(value, str) or VERSION.fullmatch(value) is None:
        raise ValueError(f"invalid version {value!r}; expected X.Y.Z or X.Y.Z-beta.N")
    return value


def replace_one(pattern, value, text, label):
    updated, count = re.subn(pattern, lambda match: match[1] + value + match[2], text)
    if count != 1:
        raise ValueError(f"expected exactly one {label}, found {count}")
    return updated


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("check")
    commands.add_parser("set").add_argument("version")
    arguments = parser.parse_args()
    if arguments.command == "set":
        require_version(arguments.version)

    plist_path = ROOT / "apps/macos/Sources/VoxClip/Info.plist"
    helper_path = ROOT / "apps/macos/Sources/voxclip-scene/Info.plist"
    props_path = ROOT / "apps/windows/Directory.Build.props"
    plist_bytes = plist_path.read_bytes()
    plist = plistlib.loads(plist_bytes)
    macos_version = require_version(plist.get("CFBundleShortVersionString"))
    props_text = props_path.read_bytes().decode("utf-8")
    versions = ET.fromstring(props_text).findall("./{*}PropertyGroup/{*}Version")
    if len(versions) != 1:
        raise ValueError("Directory.Build.props must contain exactly one Version")
    windows_version = require_version(versions[0].text)
    helper_bytes = helper_path.read_bytes()
    helper = plistlib.loads(helper_bytes)

    if arguments.command == "check":
        if macos_version != windows_version:
            raise ValueError(f"version mismatch: macOS {macos_version}, Windows {windows_version}")
        for key in ("CFBundleShortVersionString", "CFBundleVersion"):
            if helper.get(key) != plist.get(key):
                raise ValueError(f"version mismatch: the scene helper's {key} is {helper.get(key)!r}, the app's {plist.get(key)!r}")
        check_source_versions(ROOT, macos_version)
        print(f"ok version {macos_version} (macOS and Windows)")
        return

    build = plist.get("CFBundleVersion")
    if not isinstance(build, str) or re.fullmatch(r"[0-9]+", build) is None:
        raise ValueError("CFBundleVersion must be a non-negative integer string")
    same_version = arguments.version == macos_version
    updated_plist = dict(plist, CFBundleShortVersionString=arguments.version,
                         CFBundleVersion=build if same_version else str(int(build) + 1))
    if plist_bytes.startswith(b"bplist"):
        updated_bytes = plistlib.dumps(updated_plist, fmt=plistlib.FMT_BINARY, sort_keys=False)
    else:
        text = plist_bytes.decode("utf-8")
        for key in ("CFBundleShortVersionString", "CFBundleVersion"):
            text = replace_one(r"(<key>\s*" + key + r"\s*</key>\s*<string>)[^<]*(</string>)",
                               updated_plist[key], text, key)
        updated_bytes = text.encode("utf-8")
        if plistlib.loads(updated_bytes) != updated_plist:
            raise ValueError("updated plist failed round-trip validation")
    helper_text = helper_bytes.decode("utf-8")
    for key in ("CFBundleShortVersionString", "CFBundleVersion"):
        helper_text = replace_one(r"(<key>\s*" + key + r"\s*</key>\s*<string>)[^<]*(</string>)",
                                  updated_plist[key], helper_text, "scene helper " + key)
    updated_helper = helper_text.encode("utf-8")
    if plistlib.loads(updated_helper) != dict(helper, CFBundleShortVersionString=updated_plist["CFBundleShortVersionString"],
                                              CFBundleVersion=updated_plist["CFBundleVersion"]):
        raise ValueError("updated scene helper plist failed round-trip validation")
    updated_props = replace_one(r"(<Version(?:\s[^>]*)?>)[^<]*(</Version>)", arguments.version,
                                props_text, "Version element").encode("utf-8")
    ET.fromstring(updated_props)

    staged = []
    try:
        for path, data in ((plist_path, updated_bytes), (helper_path, updated_helper), (props_path, updated_props)):
            with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".version-", delete=False) as output:
                temporary = Path(output.name)
                staged.append((temporary, path))
                output.write(data)
            temporary.chmod(stat.S_IMODE(path.stat().st_mode))
        for temporary, path in staged:
            os.replace(temporary, path)
    finally:
        for temporary, _ in staged:
            temporary.unlink(missing_ok=True)
    kept = " (unchanged for the same version)" if same_version else ""
    print(f"set version {arguments.version}, macOS build {updated_plist['CFBundleVersion']}{kept}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, plistlib.InvalidFileException, ET.ParseError) as error:
        print(f"version: {error}", file=sys.stderr)
        sys.exit(1)
