"""Convert between .ipynb and the "# %%" text edited in Neovim (stdlib only).

read  NOTEBOOK        print the notebook as text
write BASE TARGET     merge text from stdin into BASE and save it as TARGET

Cells that were not edited keep their original JSON, so outputs, ids and
metadata survive and an unmodified notebook is written back byte for byte.
"""

import difflib
import json
import os
import re
import shutil
import sys
import tempfile
import uuid

MARKER = re.compile(r"# %%(?: \[(markdown|raw)\])?\s*$")


def source(cell):
    src = cell["source"]
    return src if isinstance(src, str) else "".join(src)


def key(cell):
    return cell["cell_type"], source(cell)


def render(cells):
    out = []
    for i, (kind, src) in enumerate(cells):
        if i:
            out.append("")
        out.append("# %%" if kind == "code" else f"# %% [{kind}]")
        lines = src.split("\n")
        if kind != "code":
            lines = [f"# {line}" if line else "#" for line in lines]
        out.extend(lines)
    return "\n".join(out)


def parse(text):
    cells = []
    for line in text.split("\n"):
        marker = MARKER.match(line)
        if marker:
            cells.append((marker[1] or "code", []))
        elif cells:
            cells[-1][1].append(line)
        elif line.strip():  # text above the first marker becomes a code cell
            cells.append(("code", [line]))
    result = []
    for i, (kind, lines) in enumerate(cells):
        if i < len(cells) - 1 and lines and lines[-1] == "":
            lines = lines[:-1]  # the separator added by render()
        if kind != "code":
            lines = [
                line[2:] if line.startswith("# ") else "" if line == "#" else line
                for line in lines
            ]
        result.append((kind, "\n".join(lines)))
    return result


def new_cell(nb, kind):
    cell = {"cell_type": kind}
    if kind == "code":
        cell["execution_count"] = None
    if (nb["nbformat"], nb["nbformat_minor"]) >= (4, 5):
        cell["id"] = uuid.uuid4().hex[:8]
    cell["metadata"] = {}
    if kind == "code":
        cell["outputs"] = []
    cell["source"] = []
    return cell


def merge(nb, cells):
    old = nb["cells"]
    old_keys = [key(c) for c in old]
    merged = []
    matcher = difflib.SequenceMatcher(None, old_keys, cells, autojunk=False)
    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        if tag == "equal":
            merged.extend(old[i1:i2])
            continue
        # Pair each edited cell with the most similar old cell of its type,
        # keeping the order, so outputs stay with the cell they came from.
        start = i1
        for kind, src in cells[j1:j2]:
            best, score = None, 0.5
            for i in range(start, i2):
                if old_keys[i][0] == kind:
                    ratio = difflib.SequenceMatcher(None, old_keys[i][1], src).ratio()
                    if ratio > score:
                        best, score = i, ratio
            if best is None and i2 - i1 == j2 - j1 == 1 and old_keys[i1][0] == kind:
                best = i1  # a single cell rewritten in place
            if best is None:
                cell = new_cell(nb, kind)
            else:
                cell, start = old[best], best + 1
            as_string = isinstance(cell["source"], str)
            cell["source"] = src if as_string else re.findall(r"[^\n]*\n|[^\n]+", src)
            merged.append(cell)
    nb["cells"] = merged


def load(path):
    with open(path, encoding="utf-8", newline="") as f:
        raw = f.read()
    try:
        nb = json.loads(raw)
    except ValueError as error:
        sys.exit(f"{path} is not valid JSON: {error}")
    if nb.get("nbformat") != 4:
        sys.exit("only nbformat 4 notebooks are supported")
    return raw, nb


def read(path):
    _, nb = load(path)
    cells = [key(c) for c in nb["cells"]]
    text = render(cells)
    if parse(text) != cells:
        sys.exit("this notebook has a cell that cannot be shown as '# %%' text safely")
    sys.stdout.write(text)


def write(base, target):
    cells = parse(sys.stdin.read())
    if os.path.exists(base) and os.path.getsize(base):
        raw, nb = load(base)
    else:
        raw = "{\n \n}\n"
        python = {"display_name": "Python 3", "language": "python", "name": "python3"}
        nb = {
            "cells": [],
            "metadata": {"kernelspec": python, "language_info": {"name": "python"}},
            "nbformat": 4,
            "nbformat_minor": 5,
        }
    merge(nb, cells)
    indent = re.match(r"\{\r?\n( +|\t+)", raw)
    text = json.dumps(nb, indent=indent[1] if indent else None, ensure_ascii=False)
    if raw.endswith("\n"):
        text += "\n"

    # Replace atomically: a failure must never leave a half-written notebook.
    target = os.path.realpath(target)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(target), prefix=".ipynb-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        if os.path.exists(target):
            shutil.copymode(target, tmp)
        else:
            umask = os.umask(0)
            os.umask(umask)
            os.chmod(tmp, 0o666 & ~umask)
        os.replace(tmp, target)
    except BaseException:
        os.unlink(tmp)
        raise


if __name__ == "__main__":
    sys.stdin.reconfigure(encoding="utf-8", newline="")
    sys.stdout.reconfigure(encoding="utf-8", newline="")
    {"read": read, "write": write}[sys.argv[1]](*sys.argv[2:])
