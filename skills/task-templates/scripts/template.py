#!/usr/bin/env python3
"""Pick a ready-made ARTEX task template, fill the target, and print the
description and goal to start it with spawn_task.

Usage:
  template.py list [KEYWORD]         list templates (optionally filtered)
  template.py show ID TARGET [--lang LANG]   print one filled template
  template.py catalog [--lang LANG]  print every template, filled with <target>

The catalog lives in templates.json next to this script. The templates never
widen their own scope: every goal stays on a single authorized target,
read-only unless the request says otherwise, with no denial-of-service, no
high-volume scanning and no password brute force.
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "templates.json")

SCOPE = {
    "web": "only <target> and its own pages",
    "api": "only the <target> API",
    "svc": "only <target> (and the one port, if a port is named)",
    "net": "only the owner's own network <target>",
    "iot": "only the device <target>",
    "cms": "only <target>",
    "tls": "only <target>",
    "dns": "only the owner's domain <target>",
    "mail": "only the owner's domain <target>",
    "cloud": "only <target>",
    "ad": "only the owner's own Active Directory domain <target>",
    "cld": "only the owner's own cloud account or resource <target>",
    "k8s": "only the owner's own cluster <target>",
    "aad": "only <target> and its own endpoints",
    "wad": "only <target> and its own pages",
    "sup": "only the owner's own repository, pipeline, image or registry <target>",
    "nia": "only the owner's own network or device <target>",
    "meth": "only <target> and the assets the owner authorized with it",
}

CATLABEL = {
    "web": "Web app", "api": "API", "svc": "Host / service", "net": "Network",
    "iot": "Device", "cms": "Known stack", "tls": "TLS", "dns": "DNS",
    "mail": "Email", "cloud": "Exposed files",
    "ad": "Active Directory", "cld": "Cloud", "k8s": "Kubernetes",
    "aad": "Auth / API (adv)", "wad": "Web (adv)", "sup": "Supply chain",
    "nia": "Network (adv)", "meth": "Methodology",
}

LANG = {
    "en": "Write the report in the requester's language.",
    "pt": "Escreva o relatorio em portugues.",
    "es": "Escribe el informe en espanol.",
}


def load():
    with open(DATA, encoding="utf-8") as f:
        return json.load(f)


def by_id(rows, tid):
    for r in rows:
        if r["id"] == tid:
            return r
    return None


def goal(row, target, lang):
    obj = row["obj"].replace("<target>", target)
    scope = SCOPE[row["cat"]].replace("<target>", target)
    tail = LANG.get(lang, LANG["en"])
    std = row.get("std")
    meth = f"Methodology: {std}. " if std else ""
    return (
        f"{obj} The owner authorized this test and {target} belongs to them. "
        f"Scope: {scope}; touch nothing outside it. "
        "Rules: no denial-of-service and no high-volume scanning; no password "
        "brute force; change, delete or disrupt nothing; stop and record what "
        "you find. Done when the findings and the checks that were run are "
        f"recorded, even if nothing was found. {meth}{tail}"
    )


def description(row, target):
    return f"{row['name']} - {target}"


def cmd_list(rows, args):
    q = args[0].lower() if args else ""
    cat_exact = q in CATLABEL
    lvl_exact = q in ("core", "master")
    shown = 0
    for r in rows:
        lvl = r.get("level", "core")
        if cat_exact:
            if r["cat"] != q:
                continue
        elif lvl_exact:
            if lvl != q:
                continue
        else:
            hay = f"{r['id']} {r['cat']} {r['name']} {r['obj']} {lvl} {r.get('std','')}".lower()
            if q and q not in hay:
                continue
        tag = "  [master]" if lvl == "master" else ""
        print(f"{r['id']}  {r['name']}  ({CATLABEL[r['cat']]}){tag}")
        shown += 1
    if q and shown == 0:
        print(f"No template matches '{q}'. Run: template.py list")
    else:
        hint = "" if q else " (try a keyword, or: list master / list core)"
        print(f"\n{shown} template(s).{hint} Next: template.py show <id> <target>")


def parse_lang(args):
    lang = "en"
    rest = []
    i = 0
    while i < len(args):
        if args[i] == "--lang" and i + 1 < len(args):
            lang = args[i + 1].lower()
            i += 2
        elif args[i].startswith("--lang="):
            lang = args[i].split("=", 1)[1].lower()
            i += 1
        else:
            rest.append(args[i])
            i += 1
    return lang, rest


def cmd_show(rows, args):
    lang, rest = parse_lang(args)
    if len(rest) < 2:
        print("Usage: template.py show <id> <target> [--lang pt]")
        return 2
    tid, target = rest[0], rest[1].strip()
    if not target or any(c.isspace() for c in target) or target == "<target>":
        print("Give one real target, e.g. example.com or 192.168.0.10")
        return 2
    row = by_id(rows, tid)
    if not row:
        print(f"No template with id '{tid}'. Run: template.py list")
        return 2
    print(f"DESCRIPTION: {description(row, target)}")
    print(f"GOAL: {goal(row, target, lang)}")
    return 0


def cmd_catalog(rows, args):
    lang, _ = parse_lang(args)
    cur = None
    for r in rows:
        if r["cat"] != cur:
            cur = r["cat"]
            print(f"\n## {CATLABEL[cur]}\n")
        print(f"### {r['id']} - {r['name']}")
        print(f"- description: {description(r, '<target>')}")
        print(f"- goal: {goal(r, '<target>', lang)}\n")


def main(argv):
    rows = load()
    cmd = argv[0] if argv else "list"
    if cmd == "list":
        cmd_list(rows, argv[1:])
        return 0
    if cmd == "show":
        return cmd_show(rows, argv[1:])
    if cmd == "catalog":
        cmd_catalog(rows, argv[1:])
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
