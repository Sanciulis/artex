---
name: task-templates
description: Pick a ready-made, well-scoped ARTEX task from a catalog of 147 security checks (80 core, 67 master-level, including 7 full-engagement templates mapped to OWASP, PTES, NIST and OSSTMM) and start it. Use it when the user asks to test, check or scan a target and you want a proven task instead of writing one from scratch.
---

# Task templates

A catalog of 147 ready-made tasks. The 80 core checks cover web app, API, host
service, network, device, known stacks, TLS, DNS, email and exposed files. The
master-level checks cover Active Directory, cloud (AWS/Azure/GCP), Kubernetes,
advanced auth/API (JWT, OAuth, SSRF), advanced web (SSTI, XXE, deserialization,
request smuggling), supply chain, and advanced network/infra. Seven
full-engagement templates (`meth-*`) run a whole assessment following a named
methodology: OWASP WSTG, OWASP API Security, PTES, NIST SP 800-115 and OSSTMM.
Every template's goal also cites the standard it follows, so the report can
name it. Pick one, fill in the target, and start it. Do not write a task from
scratch when one of these fits.

For the user's home network, router or a home device, prefer the
`start-home-check` skill. For a Meta bug bounty asset, use `bug-bounty-meta`
first to confirm scope.

## 1. Find the template

```
python3 ${SKILL_DIR}/scripts/template.py list <keyword>
```

Use a keyword from the request (for example `login`, `idor`, `tls`,
`wordpress`, `ports`, `camera`, `spf`, `kerbero`, `iam`, `rbac`, `ssrf`,
`jwt`). `list master` / `list core` filter by level; a category name filters
to it (`list meth` for the full-engagement templates, `list ad`, `list k8s`);
a standard name filters by methodology (`list owasp`, `list ptes`, `list nist`,
`list osstmm`). With no keyword it lists all 147. Each line is
`id  name  (category)`, with `[master]` on the advanced ones.

When the user wants a complete assessment rather than one check, use a
`meth-*` template: it seeds a broad, phased goal that the planner breaks down.

## 2. Build the task

```
python3 ${SKILL_DIR}/scripts/template.py show <id> <target>
```

`<target>` is the one address or URL from the request (for example
`example.com`, `https://app.example.com`, `192.168.0.10`). The output has a
`DESCRIPTION:` line and a `GOAL:` block. Before you go on, be sure the target
belongs to the user or is otherwise authorized; if not, stop and ask.

## 3. Start it

Call `spawn_task` once with that description and goal, `seed_first_intent`
true, `timeout_seconds` 1800. Tell the user the task number it returns. If the
call fails, show the error; do not retry blindly.

## Rules

- Reply to the user in their language. Add `--lang pt` (or `es`) to the show
  command when you want the goal text itself in that language.
- Never widen a template's scope or drop its rules. One target, read-only
  unless the user asked for more, no denial-of-service, no brute force.
- Report only what the task actually found.
