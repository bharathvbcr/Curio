#!/usr/bin/env python3
"""Verify that Swift sources do not contain redundant availability guards at or below OS 26.0.

All iOS targets require iOS 26.0 and all macOS targets require macOS 26.0.
This script fails if any Swift file under `ios/` or `macos/` uses `#available`,
`#unavailable`, or `@available` targeting iOS or macOS version 26.0 or lower.

Allowed constructs:
- Higher OS version checks (e.g. `#available(iOS 26.1, *)`, `#available(iOS 27, macOS 27, *)`)
- Non-version annotations (e.g. `@available(*, deprecated)`, `@available(*, unavailable)`)
- Deprecation/obsoletion annotations (e.g. `@available(iOS, deprecated: 26.0)`)
"""

from __future__ import annotations

import pathlib
import re
import sys
from dataclasses import dataclass

FLOOR_VERSIONS: dict[str, tuple[int, int, int]] = {
    "iOS": (26, 0, 0),
    "macOS": (26, 0, 0),
}

SKIP_DIRS = {".build", ".git", ".swiftpm", "DerivedData", "Pods"}

AVAIL_START_RE = re.compile(r"(?:#available|#unavailable|@available)\s*\(")
SHORTHAND_PLATFORM_RE = re.compile(r"^\s*(iOS|macOS)\s+(\d+(?:\.\d+){0,2})\s*$")
BARE_PLATFORM_RE = re.compile(r"^\s*(iOS|macOS)\s*$")
INTRODUCED_RE = re.compile(r"^\s*introduced\s*:\s*(\d+(?:\.\d+){0,2})\s*$")


@dataclass(frozen=True)
class Violation:
    path: pathlib.Path
    line: int
    platform: str
    version: str
    floor: str
    snippet: str


def parse_version(raw: str) -> tuple[int, int, int]:
    parts = [int(p) for p in raw.split(".")]
    while len(parts) < 3:
        parts.append(0)
    return (parts[0], parts[1], parts[2])


def format_floor(ver: tuple[int, int, int]) -> str:
    return f"{ver[0]}.{ver[1]}" if ver[2] == 0 else f"{ver[0]}.{ver[1]}.{ver[2]}"


def strip_comments_and_strings(source: str) -> str:
    """Replace Swift comments and string literals with spaces while preserving newlines."""
    out: list[str] = []
    n = len(source)
    i = 0

    while i < n:
        ch = source[i]

        # Single-line comment: // ...
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            out.append("  ")
            i += 2
            while i < n and source[i] != "\n":
                out.append(" ")
                i += 1
            continue

        # Nested block comment: /* ... */
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            depth = 1
            out.append("  ")
            i += 2
            while i < n and depth > 0:
                if source[i] == "/" and i + 1 < n and source[i + 1] == "*":
                    depth += 1
                    out.append("  ")
                    i += 2
                elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    depth -= 1
                    out.append("  ")
                    i += 2
                else:
                    out.append("\n" if source[i] == "\n" else " ")
                    i += 1
            continue

        # String literal (including raw strings #"..."# and multiline """...""")
        if ch == "#" or ch == '"':
            j = i
            while j < n and source[j] == "#":
                j += 1
            hashes = j - i
            if j < n and source[j] == '"':
                if source[j : j + 3] == '"""':
                    delim = '"""' + ("#" * hashes)
                    start_len = hashes + 3
                    multiline = True
                else:
                    delim = '"' + ("#" * hashes)
                    start_len = hashes + 1
                    multiline = False

                out.append(" " * start_len)
                i += start_len
                escape_seq = "\\" + ("#" * hashes)
                while i < n:
                    if not multiline and source[i] == "\n":
                        out.append("\n")
                        i += 1
                        break
                    if source.startswith(escape_seq, i):
                        skip = len(escape_seq) + (1 if i + len(escape_seq) < n else 0)
                        for k in range(skip):
                            out.append("\n" if source[i + k] == "\n" else " ")
                        i += skip
                        continue
                    if source.startswith(delim, i):
                        out.append(" " * len(delim))
                        i += len(delim)
                        break
                    out.append("\n" if source[i] == "\n" else " ")
                    i += 1
                continue

        out.append(ch)
        i += 1

    return "".join(out)


def extract_balanced_parens(text: str, open_paren_idx: int) -> tuple[str, int] | None:
    """Return (inner_content, close_paren_idx) for the matching ')'."""
    depth = 1
    i = open_paren_idx + 1
    n = len(text)
    while i < n and depth > 0:
        if text[i] == "(":
            depth += 1
        elif text[i] == ")":
            depth -= 1
            if depth == 0:
                return text[open_paren_idx + 1 : i], i
        i += 1
    return None


def scan_source(path: pathlib.Path, source: str) -> list[Violation]:
    cleaned = strip_comments_and_strings(source)
    violations: list[Violation] = []

    for match in AVAIL_START_RE.finditer(cleaned):
        open_idx = match.end() - 1
        extracted = extract_balanced_parens(cleaned, open_idx)
        if extracted is None:
            continue
        inner, close_idx = extracted
        line = source.count("\n", 0, match.start()) + 1
        raw_snippet = " ".join(source[match.start() : close_idx + 1].split())
        parts = [part.strip() for part in inner.split(",") if part.strip()]
        if not parts:
            continue

        # Long form: @available(iOS, introduced: 26.0, ...)
        bare_match = BARE_PLATFORM_RE.match(parts[0])
        if bare_match:
            platform = bare_match.group(1)
            for part in parts[1:]:
                intro_match = INTRODUCED_RE.match(part)
                if intro_match:
                    ver_str = intro_match.group(1)
                    floor = FLOOR_VERSIONS[platform]
                    if parse_version(ver_str) <= floor:
                        violations.append(
                            Violation(
                                path=path,
                                line=line,
                                platform=platform,
                                version=ver_str,
                                floor=format_floor(floor),
                                snippet=raw_snippet,
                            )
                        )
            continue

        # Shorthand form: #available(iOS 26, macOS 26, *) or @available(iOS 26, *)
        for part in parts:
            short_match = SHORTHAND_PLATFORM_RE.match(part)
            if not short_match:
                continue
            platform, ver_str = short_match.group(1), short_match.group(2)
            floor = FLOOR_VERSIONS[platform]
            if parse_version(ver_str) <= floor:
                violations.append(
                    Violation(
                        path=path,
                        line=line,
                        platform=platform,
                        version=ver_str,
                        floor=format_floor(floor),
                        snippet=raw_snippet,
                    )
                )

    return violations


def iter_swift_files(roots: list[pathlib.Path]) -> list[pathlib.Path]:
    files: list[pathlib.Path] = []
    for root in roots:
        if root.is_file():
            if root.suffix == ".swift":
                files.append(root)
            continue
        if not root.exists():
            continue
        for path in sorted(root.rglob("*.swift")):
            if any(part in SKIP_DIRS for part in path.parts):
                continue
            files.append(path)
    return files


def main(argv: list[str]) -> int:
    roots = [pathlib.Path(arg) for arg in argv] if argv else [pathlib.Path("ios"), pathlib.Path("macos")]
    swift_files = iter_swift_files(roots)

    all_violations: list[Violation] = []
    for path in swift_files:
        source = path.read_text(encoding="utf-8")
        all_violations.extend(scan_source(path, source))

    if all_violations:
        print(
            "ERROR: Found redundant availability guards at or below the iOS 26.0 / macOS 26.0 deployment floor:",
            file=sys.stderr,
        )
        for v in all_violations:
            print(
                f"  {v.path}:{v.line}: {v.snippet} ({v.platform} {v.version} <= {v.floor})",
                file=sys.stderr,
            )
        return 1

    print(f"OK: Checked {len(swift_files)} Swift files; no redundant iOS/macOS <= 26.0 availability guards found.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
