---
name: explain-results
description: Explain the results of an ARTEX task in plain words, with what to fix first. Use it when the user asks what a task found, whether a device is safe, or what to do now.
---

# Explain the results

## 1. Read the task

1. If the user gave no task number, call `list_tasks` and use the newest one that matches.
2. Call `list_task_findings` with that `task_id`.
3. Call `get_task_graph` with the same `task_id`, to see the facts and whether the task finished.

## 2. Answer in the user's language

Use short sentences and no jargon, in this order:

1. **Result:** one sentence. If the task stopped early or has no facts, say that the check did not finish. Do not say that everything is safe.
2. **Fix first:** at most 5 findings, the most serious first. For each one, say what it is, why it matters and how to fix it.
3. **Please confirm:** open services or devices that only the owner can recognize.
4. **Not checked:** what the task says it did not check.

## Rules

- Use only what the tools returned. Do not add common problems that were not found.
- Menus differ between devices. If you do not know the model, say what to look for instead of inventing a menu path.
- Do not suggest a factory reset because of these results.
- Do not change the task or its findings.
