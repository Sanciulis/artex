# ARTEX on a rooted Android phone (Magisk module)

`android/` builds a Magisk module that runs ARTEX, PostgreSQL and the toolchain of
`Dockerfile.safe` in a private Debian chroot. Docker is not needed.

> **Experimental.** The life cycle is tested on x86-64 Linux with
> `android/test-module.sh`. It has not been confirmed on a phone yet.

## Requirements

- 64-bit ARM phone with Magisk (its BusyBox runs the scripts).
- A kernel with `CONFIG_SYSVIPC`: `/proc/sysvipc` must exist, because PostgreSQL
  needs System V shared memory. Many stock kernels leave it out; the installer
  checks and stops.
- 6 GB free on `/data`, and about 1 GB of download during the setup.
- Mount namespaces. PID namespaces are used when available (see Isolation).

## Install

1. Flash the zip in Magisk and reboot.
2. On Wi-Fi, open **Modules > ARTEX > Action**, or run `su -c artexctl setup`.
   If it stops halfway, run it again: it continues.
3. Read the generated password with `su -c artexctl password`.
4. Open <http://127.0.0.1:8787> on the phone and sign in as `ARTEX`.
5. Configure a model under **System > LLM** and click **Set active**.

`su -c artexctl help` lists the other commands (`start`, `stop`, `status`,
`logs -f`, `shell`, `reset-password`, `setup --rebuild`).

## Files

| Path | Content |
| --- | --- |
| `/data/artex/artex.env` | Settings and generated passwords, mode 0600. Apply with `artexctl restart` |
| `/data/artex/state/` | Database, evidence, signing key and skills. Back this up while stopped |
| `/data/artex/rootfs/` | Debian system. Disposable: `setup --rebuild` recreates it |
| `/data/artex/logs/` | Logs, rotated at 10 MB |

Removing the module deletes the Debian system and keeps `artex.env`, `state/` and
`logs/`. Delete `/data/artex` by hand to erase everything.

## Resources

`MEMORY_LIMIT_MB` (default 2560) caps everything together through the v1 memory
controller, when the kernel has it. `ARTEX_TOOL_MEMORY_LIMIT_MB` caps each command.
On a phone with little free memory, lower the worker count in the console and
avoid browser tasks. Tasks stall while the phone is in deep sleep unless
`WAKELOCK=1`, which drains the battery.

## Isolation

- The console and recording proxy listen on `127.0.0.1` only. PostgreSQL has no
  TCP port, so it does not clash with another one on the phone.
- Every app on the phone can reach `127.0.0.1`. The first start therefore sets a
  random console password at once instead of leaving the setup page open.
- ARTEX runs as root inside the chroot, with Docker's default capabilities minus
  `SYS_CHROOT` and `MKNOD`, `no_new_privs`, its own mount, IPC and PID namespaces,
  and a `/dev` without block devices.
- Without a PID namespace, agents can see and signal Android processes.
  `artexctl` prints a warning in that case.
- The network is the phone's own. Agents can reach whatever the phone can.
- Unlike the compose setup, PostgreSQL shares the chroot with the agents, so it is
  not isolated from them.

This is weaker than a separate machine. Do not use a phone with sensitive data.

## Build

```bash
android/build-module.sh   # needs Go, Node 22, curl, jq and zip
```

The zip lands in `dist/android/`. The Debian base layer, Node.js and the Playwright
packages are pinned; Debian packages come from the signed trixie repositories.

To test the scripts on a PC:

```bash
ARTEX_ANDROID_ARCH=amd64 android/build-module.sh
sudo android/test-module.sh dist/android/stage-amd64
```
