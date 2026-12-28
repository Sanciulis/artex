---
name: skill-maker
description: Create a new ARTEX skill at once from one sentence. Use it when the user asks to create, make or change a skill, or wants ARTEX to remember how to do something.
---

# Make a skill

Turn the user's sentence into a working skill now. Do not interview the user: make reasonable choices and say which ones you made. Ask one question only if you cannot tell what the skill should do.

## 1. Choose the agent

- **Worker:** the skill runs commands or checks a device, site or network. It has `Bash` with `nmap`, `curl`, `dig` and `python3`, plus `record_fact` and `report_finding`.
- **Auto:** the skill works from the chat. It starts tasks with `spawn_task`, or reads and explains results with `list_tasks`, `list_task_findings` and `get_task_graph`.

## 2. Create it

Call `create_skill` once:

- `name`: 2 to 4 short words with hyphens, such as `printer-check`. Only `a-z`, `0-9` and `-`.
- `description`: one line that says what it does and when to use it, under 300 characters. **Do not use a colon, a `#` or quotes**, because they break the file.
- `instructions`: the text below, filled in, under 60 lines.

```
# <Title>

<One sentence: what the result is.>

**Limits:** <what it must not touch or do>

## Steps

1. <One action, with the exact command or tool name.>
2. <Next action.>
3. <How to record or show the result.>

## Rules

- Write in the user's language.
- Report only what the tools returned.
- If a step fails twice, say so and stop.
```

Writing the steps:

- At most 6 steps, one action each. Prefer one command that does the job.
- Write real commands. Use `<target>` only for what changes on each use.
- A command must finish within 2 minutes.
- Use only the tools named in step 1. Do not invent tools or options.
- Worker skills end with one `record_fact`. They use `report_finding` only for a problem seen in the output.
- **Limits** always says: only the target given in the request, and only what the owner authorized. Unless the user asked for more, add: read-only, no passwords tried, nothing changed.
- Never put a password, key or token in a skill.

If the tool says that the skill already exists, choose another name. Do not overwrite a skill the user did not ask to change.

## 3. Answer

Only after the tool answers `skill created`, tell the user in their language:

1. The name, and in one sentence what it does.
2. The last step, which only they can do: open **System > Skills**, choose the skill, read it and tick **Worker** or **Auto**. It does not work before that.
3. One example sentence to use in the chat. For a Worker skill: `Create a task that uses the <name> skill on <target>`.

If the tool returned an error, show the error. Never say that a skill was created without that answer.

## Changing a skill

Read it with `Bash`: `cat ${SKILL_DIR}/../<name>/SKILL.md`. Then call `update_skill_file` with the `name` and the **whole** new text as `content`, including the first lines between `---`. Tell the user what changed.
