#!/usr/bin/env python3
"""Check that the shell (Lisp) and the service (Rust) mean the same thing.

A call of a method or with a parameter that the service does not know fails only
when somebody opens that screen, so it is looked for here, without starting anything:

1. every method the shell calls exists in the service;
2. every parameter it sends is read by that method;
3. every `emacs-os-...` function or variable that is used is defined.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
LISP = sorted((ROOT / "lisp" / "emacs-os").glob("*.el"))
SERVICE = ROOT / "emacs-os" / "daemon" / "src" / "main.rs"
CALL = re.compile(r'\((?:emacs-os-rpc(?:-safe|-async)?\s+|emacs-os-ui-async\s+(?:"[^"]*"|\([^()]*\))\s+)"([a-z_.]+)"')
DEFINITION = re.compile(
    r"\((?:cl-)?(?:defun|defmacro|defsubst|defvar|defvar-local|defconst|defface|defcustom|defgroup|"
    r"define-derived-mode|define-minor-mode|define-error|defalias|declare-function)\s+'?([^\s()]+)"
)
# From the C core, or names that are no symbols of ours (features, a mode's own names, a property prefix).
KNOWN = {"emacs-os-version", "emacs-os-runtime-info", "emacs-os"}


def service_methods() -> dict[str, str]:
    """Method name -> the source of its match arm."""
    source = SERVICE.read_text(encoding="utf-8").split("#[cfg(test)]")[0]
    arms: dict[str, list[str]] = {}
    current: list[str] = []
    for line in source.splitlines():
        start = re.match(r'\s{8}((?:"[a-z_.]+"\s*\|?\s*)+)=>', line)
        if start:
            current = re.findall(r'"([a-z_.]+)"', start.group(1))
        for name in current:
            arms.setdefault(name, []).append(line)
    return {name: "\n".join(lines) for name, lines in arms.items()}


def end_of_form(text: str, start: int) -> int:
    """Index after the Lisp form that begins at START."""
    depth, i, in_string = 0, start, False
    while i < len(text):
        c = text[i]
        if c == "\\":
            i += 2
            continue
        if c == '"':
            in_string = not in_string
        elif not in_string:
            if c == ";":
                i = text.find("\n", i)
                continue
            depth += (c == "(") - (c == ")")
            if depth == 0:
                return i + 1
        i += 1
    return len(text)


def main() -> int:
    methods = service_methods()
    others = "\n".join(p.read_text(encoding="utf-8") for p in SERVICE.parent.glob("*.rs"))
    problems: list[str] = []
    calls = 0
    for path in LISP:
        text = path.read_text(encoding="utf-8")
        for m in CALL.finditer(text):
            calls += 1
            name, line = m.group(1), text.count("\n", 0, m.start()) + 1
            if name not in methods:
                problems.append(f"{path.name}:{line}: the service has no method {name}")
                continue
            form = text[m.end() : end_of_form(text, m.start())]
            # The parameters are the alist right after the name.
            alist = re.match(r"\s*([`']\()", form)
            if not alist:
                continue
            params = form[alist.start(1) : end_of_form(form, alist.start(1) + 1)]
            for key in set(re.findall(r"\(([a-z_]+) \. ", params)):
                # Some are read elsewhere: by a function that gets all of them, a structure, or the
                # helpers that find the account a call is for.
                handed_on = re.search(r"\bparams\b(?!\s*\[)|from_value|\baccount\(\)|\bmail_account\(", methods[name])
                if f'"{key}"' not in methods[name] and not (handed_on and re.search(rf"\b{key}\b", others)):
                    problems.append(f"{path.name}:{line}: {name} does not read {key}")

    sources = {p.name: p.read_text(encoding="utf-8") for p in LISP}
    defined = set(KNOWN)
    for text in sources.values():
        defined.update(DEFINITION.findall(text))
        defined.update(re.findall(r"\(provide '([^\s()]+)\)", text))
    for name, text in sources.items():
        code = re.sub(r'"(?:\\.|[^"\\])*"', '""', re.sub(r"(?m)^\s*;.*$", "", text))
        for symbol in sorted(set(re.findall(r"(?<![\w*/-])emacs-os-[A-Za-z0-9*/+-]*[A-Za-z0-9*+]", code)) - defined):
            if symbol.endswith(("-map", "-hook", "-mode-syntax-table")):  # made by define-derived-mode
                continue
            if re.search(rf"'{re.escape(symbol)}(?![\w-])", code) and not re.search(rf"(?:\(|#'){re.escape(symbol)}(?![\w-])", code):
                continue  # a quoted name that is only data, such as a text property
            problems.append(f"{name}: {symbol} is not defined anywhere")

    if calls < 100:
        problems.append(f"only {calls} calls were found; this check no longer sees the shell")
    for p in problems:
        print("FAIL", p)
    print(f"{calls} calls of {len(methods)} methods checked, {len(problems)} problems")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
