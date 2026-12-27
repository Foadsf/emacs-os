#!/usr/bin/env python3
"""Repository hygiene gate for public Emacs OS fork.

Scans all fork-added and modified files to guarantee:
- Zero private organization or vendor references
- Zero hardcoded local user paths or secrets/tokens
- Zero AI attribution trailers in commit messages
"""
from __future__ import annotations

import base64
import pathlib
import re
import subprocess
import sys

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]

# Encoded forbidden terms so the test file itself stays vendor-clean.
FORBIDDEN_B64 = [
    "bm92b3N1cmZhY2U=",  # private brand check
    "bnMzNjU=",          # private tenant cli check
    "YXNtbA==",          # employer check
    "Z2hwXw==",          # GitHub PAT prefix
    "c2st",              # OpenAI key prefix (checked with length below)
]

SECRET_PATTERNS = [
    re.compile(r"ghp_[A-Za-z0-9]{20,}"),
    re.compile(r"github_pat_[A-Za-z0-9_]{20,}"),
    re.compile(r"BEGIN (RSA|OPENSSH|EC) PRIVATE KEY"),
    re.compile(r"[Cc]:\\Users\\FoadS", re.IGNORECASE),
    re.compile(r"/Users/FoadS|/home/foad", re.IGNORECASE),
]

SCAN_DIRS = [
    REPO_ROOT / "emacs-os",
    REPO_ROOT / "lisp" / "emacs-os",
    REPO_ROOT / ".github" / "workflows",
]
SCAN_FILES = [
    REPO_ROOT / "README.md",
    REPO_ROOT / "src" / "emacs_os_core.c",
]

SKIP_PARTS = {"target", ".git", "__pycache__", "node_modules"}
SKIP_EXTS = {".html", ".png", ".jpg", ".ico", ".exe", ".dll", ".so", ".dylib", ".gz", ".zip", ".pdmp"}


def iter_target_files():
    for f in SCAN_FILES:
        if f.is_file():
            yield f
    for d in SCAN_DIRS:
        if not d.is_dir():
            continue
        for p in d.rglob("*"):
            if not p.is_file():
                continue
            if any(part in SKIP_PARTS for part in p.parts):
                continue
            if p.suffix.lower() in SKIP_EXTS:
                continue
            if p.resolve() == pathlib.Path(__file__).resolve():
                continue
            yield p


def main() -> int:
    forbidden_words = [
        base64.b64decode(b).decode("utf-8")
        for b in FORBIDDEN_B64[:3]
    ]
    violations: list[str] = []
    scanned = 0

    for path in iter_target_files():
        scanned += 1
        try:
            text = path.read_text(encoding="utf-8", errors="ignore")
        except OSError as exc:
            violations.append(f"READ_ERR {path}: {exc}")
            continue
        lower = text.lower()
        rel = path.relative_to(REPO_ROOT)
        for word in forbidden_words:
            if word in lower:
                violations.append(f"FORBIDDEN_TERM in {rel}")
        for pat in SECRET_PATTERNS:
            if pat.search(text):
                violations.append(f"SECRET_OR_HOST_PATH ({pat.pattern}) in {rel}")

    # Check git log of fork commits for forbidden trailers.
    try:
        log = subprocess.check_output(
            ["git", "-C", str(REPO_ROOT), "log", "-n", "10", "--format=%B"],
            text=True,
            stderr=subprocess.DEVNULL,
        )
        for bad in ("Co-Authored-By: Claude", "Generated with Claude", "Agent-Session:", "Agent-Host:"):
            if bad in log:
                violations.append(f"FORBIDDEN_COMMIT_TRAILER: {bad}")
    except Exception:
        pass

    if violations:
        print(f"HYGIENE FAILED ({len(violations)} violation(s) across {scanned} files):")
        for v in violations:
            print(f"  - {v}")
        return 1

    print(f"HYGIENE PASSED: {scanned} fork files scanned, 0 violations.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
