#!/usr/bin/env python3
"""Python AST bare-except gate and bytecode compile check for tracked modules. """

import ast
import os
import py_compile
import subprocess
import sys
import tempfile

if len(sys.argv) > 1:
    files = sys.argv[1:]
else:
    raw = subprocess.check_output(["git", "ls-files", "-z", "*.py"])
    files = [entry.decode("utf-8") for entry in raw.split(b"\0") if entry]

violations = []
for path in files:
    try:
        with open(path, "r", encoding="utf-8") as fh:
            source = fh.read()
        tree = ast.parse(source, filename=path)
        fd, compiled = tempfile.mkstemp(suffix=".pyc")
        os.close(fd)
        try:
            py_compile.compile(path, cfile=compiled, doraise=True)
        finally:
            try:
                os.remove(compiled)
            except OSError:
                pass
    except (OSError, UnicodeDecodeError, SyntaxError, py_compile.PyCompileError) as err:
        print(f"{path}: failed to parse Python file: {err}", file=sys.stderr)
        sys.exit(1)

    for node in ast.walk(tree):
        if isinstance(node, ast.ExceptHandler) and node.type is None:
            violations.append(f"{path}:{node.lineno}: bare except: is forbidden (RULE-025)")

if violations:
    for line in violations:
        print(line, file=sys.stderr)
    sys.exit(1)

print(f"Python AST bare-except check passed ({len(files)} file(s)).")
