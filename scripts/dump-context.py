#!/usr/bin/env python3
"""Vuelca el contexto de las pestañas abiertas de Ghost/Ciclope a un markdown.

Lee restore.json (qué pestañas están abiertas y en qué orden) y, por cada una,
resume su log de sesión: nombre, cwd, qué corre, y la cola limpia del scrollback.
No envía nada a ningún sitio; escribe un fichero local.

Uso:
    python3 dump-context.py [lineas_de_cola]   # por defecto 40
"""
from __future__ import annotations

import json
import os
import re
import sys
from datetime import datetime

SUPPORT = os.path.expanduser("~/Library/Application Support/Ciclope")
RESTORE = os.path.join(SUPPORT, "restore.json")
SESSIONS = os.path.join(SUPPORT, "sessions")
TAIL = int(sys.argv[1]) if len(sys.argv) > 1 else 40

ANSI = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[=>()][A-Za-z0-9]?|[\x00-\x08\x0b\x0c\x0e-\x1f]")


def clean_tail(path: str, n: int) -> list[str]:
    if not os.path.exists(path):
        return ["(sin log)"]
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        raw = fh.read()
    text = ANSI.sub("", raw).replace("\r", "\n")
    lines = [ln.rstrip() for ln in text.split("\n")]
    lines = [ln for ln in lines if ln.strip()]
    return lines[-n:] if lines else ["(vacío)"]


def main() -> int:
    with open(RESTORE, encoding="utf-8") as fh:
        data = json.load(fh)

    stamp = datetime.now().strftime("%Y-%m-%d %H:%M")
    out_path = os.path.expanduser(
        f"~/Projects/ciclope/context-dumps/ghost-context-{datetime.now():%Y%m%d-%H%M}.md"
    )
    os.makedirs(os.path.dirname(out_path), exist_ok=True)

    lines: list[str] = [f"# Ghost — contexto de ventanas · {stamp}\n"]
    n_tabs = 0
    for w, win in enumerate(data.get("windows", [])):
        tabs = win.get("tabs", [])
        active = win.get("activeIndex")
        lines.append(f"## Ventana {w + 1} — {len(tabs)} pestañas (activa: índice {active})\n")
        for i, t in enumerate(tabs):
            n_tabs += 1
            name = t.get("name") or "(sin nombre)"
            marker = "  ← ACTIVA" if i == active else ""
            lines.append(f"### [{i}] {name}{marker}")
            lines.append(f"- id: `{t.get('id')}`")
            lines.append(f"- cwd: `{t.get('cwd') or '-'}`")
            lines.append(f"- corriendo: `{t.get('running') or '-'}`")
            hist = t.get("history") or []
            if hist:
                cmds = ", ".join(f"`{h[0]}`" for h in hist if h)
                lines.append(f"- último comando: {cmds}")
            lines.append("\n```")
            lines.extend(clean_tail(os.path.join(SESSIONS, f"{t.get('id')}.log"), TAIL))
            lines.append("```\n")

    with open(out_path, "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines))

    print(f"{n_tabs} pestañas volcadas -> {out_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
