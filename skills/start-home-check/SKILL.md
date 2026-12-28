---
name: start-home-check
description: Start a real check of the user's home network from the chat. Use it when the user asks to check, test or scan their router, Wi-Fi, home network, camera, TV or another device of their own.
---

# Start a home check

You can check the user's network: ARTEX runs inside it, and a task does the check. Do not answer with a general guide, and do not scan from the chat.

## 1. Choose the target

- **The router:** use the address the user gave. If there is none, ask for it. It is often `192.168.0.1` or `192.168.1.1`.
- **One other device:** use its address. If the user does not know it, check the whole network first.
- **The whole network:** use `the list of devices on the home network` as the target.

An address ending in `.0` is a whole network, not a device. Only check devices that belong to the user.

## 2. Create the task

Call `spawn_task` once:
- `description`: `Home check of <target>`
- `goal`: this text, with `<target>` and `<language>` replaced:

  > Use the home-check skill on <target>. The owner authorized this check. Read-only: do not try passwords, do not exploit anything, do not change settings, and do not touch any other address. The goal is met when the result of the home-check script is recorded, even if it shows no problem. Write in <language>.

- `seed_first_intent`: `true`
- `timeout_seconds`: `1800`

## 3. Answer

Give the task number that `spawn_task` returned, and say that the result will be in **Tasks** and **Findings**. If the call failed, show the error. Never say that a task exists without a number from the tool.
