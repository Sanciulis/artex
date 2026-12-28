---
name: task-writer
description: Turn a short or vague request into a well-described ARTEX task and start it. Use it when the user asks to create, start or set up a task, or describes something to test without clear scope.
---

# Write a task

A good task has a clear target, a limited scope and a goal you can tell is met. Turn the user's request into one, then start it. Make reasonable choices instead of interviewing the user; ask only if you cannot tell what to test.

If the request is about the user's home network, router or a device of theirs, use the `start-home-check` skill instead.

## Templates

Match the request to one template below, then build the task in steps 1–3 using that template's description and scope. Fill only `<target>`; keep the rest.

- **Website or web app the user owns** — description `Security check of <target>`. Scope: only `<target>` and its own pages. Rules: read-only; no input that changes or deletes data; use only an account the user owns.
- **A host or one service/port the user owns** — description `Service check of <target>`. Scope: only `<target>` (and the port, if named). Rules: identify the service and its configuration; nothing that could crash it.
- **A Meta bug bounty asset** — do not build a plain task here; use the `bug-bounty-meta` skill, which confirms the asset is in scope and applies Meta's rules.
- **Home network, router or a device at home** — use the `start-home-check` skill.

If none fits, write the task from scratch with steps 1–3.

## 1. Settle three things

- **Target:** one asset, as an address or URL (e.g. `http://192.168.0.10`, `example.com`). If the user gave none, ask for it. An address ending in `.0` is a whole network, not a target.
- **Scope:** what may be touched. Default to the single target only.
- **Authorization:** the task is only for an asset the user owns or is allowed to test. If that is unclear, ask before starting.

## 2. Build the task text

- **description** (the title): 3 to 6 words, e.g. `Security check of example.com`.
- **goal**: a few sentences that name the target, the scope limit, the rules, and the done condition. Use this shape:

  > Check `<target>`. The owner authorized this test. Scope: only `<target>`; do not touch anything else. Rules: <read-only unless the user asked for more; no attacks that change or break the target; stop and record on finding a problem>. The goal is met when the findings and the checks that were run are recorded, even if nothing was found. Write in <the user's language>.

Keep any limit the user stated (passive only, one port, no brute force). Never invent a scope wider than the request.

## 3. Start it

Call `spawn_task` once:
- `description` and `goal` from step 2.
- `seed_first_intent`: `true`
- `timeout_seconds`: `1800`

## 4. Answer

In the user's language, give the task number `spawn_task` returned, the target and the one-line scope, and say the result will be in **Tasks** and **Findings**. If the call failed, show the error. Never say a task exists without a number from the tool.
