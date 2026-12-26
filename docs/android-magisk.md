# ARTEX on a rooted Android phone (Magisk module)

`android/` builds a Magisk module that runs ARTEX, PostgreSQL and the toolchain of
`Dockerfile.safe` in a private Debian chroot. Docker is not needed.

> **Experimental.** The life cycle is tested on x86-64 Linux with
> `android/test-module.sh`, and the app's page in a desktop browser. It has not been confirmed on a phone yet.

## Requirements

- 64-bit ARM phone with Magisk (its BusyBox runs the scripts).
- A kernel with `CONFIG_SYSVIPC`: `/proc/sysvipc` must exist, because PostgreSQL
  needs System V shared memory. Many stock kernels leave it out; the installer
  checks and stops.
- 6 GB free on `/data`, and about 1 GB of download during the setup.
- Mount namespaces. PID namespaces are used when available (see Isolation).

## Install

1. Flash the zip in Magisk and reboot. This also installs the **ARTEX** app.
2. On Wi-Fi, open the app and grant it root.
3. Follow its three steps: **Install** (it continues where it stopped if it is
   interrupted), **Create your password** and **Connect an AI**.
4. Tap **Open console** and sign in as `ARTEX`.

The app also starts, stops and restarts ARTEX, changes the settings and shows the
logs. It is in English and Portuguese, requests no Android permissions, and can run
only a fixed list of `artexctl` commands.

The same is available in a terminal: `su -c "artexctl setup"`, then
`su -c "artexctl password"`.

`su -c artexctl help` lists the other commands (`start`, `stop`, `status`,
`logs -f`, `shell`, `set-password`, `reset-password`, `setup --rebuild`).

## Local models

In the app, open **Settings**, choose **Local model** as the provider, type the
address and tap **Test connection**. The test runs from inside the chroot. It lists
the models, checks that the model calls tools and reads the context size that
Ollama, llama.cpp, LM Studio or vLLM reports. In a terminal, use
`artexctl set` with `ARTEX_LLM_PROVIDER=local`, `ARTEX_LLM_BASE_URL`,
`ARTEX_LLM_MODEL` and `ARTEX_LLM_CONTEXT_K`.

- **Run the model on a PC on the same network.** One planner request measured
  60 KB, about 15K tokens, with 41 tools. The context must be at least 32K, and
  Ollama recommends 64K for agents. Ollama defaults to 4K on a GPU with less than
  24 GB, which would cut off most of the instructions, so set it on the server.
- **The model must support tool calling.** Without it, ARTEX cannot do anything.
- **On the phone itself**, a server at `127.0.0.1` also works, but a 6 GB phone does
  not have room for a useful model and its context next to ARTEX.
- The requests, which include targets and findings, travel in plain HTTP, and Ollama
  has no password. Use a network you trust.
- `ARTEX_LLM_LOCAL_KEY` is optional. The OpenAI key is never sent to a local model.
- As with the other providers here, a profile active in the console takes precedence.
- ARTEX refuses to use the model server's address as a target.

### AIs that already run on the phone

**Settings > Look for AIs** sends one `GET /v1/models` to each TCP port open on the
phone and lists the servers compatible with OpenAI, with the environment they run in.
Each one can become:

- **the main AI**, which fills in the form above; or
- **a tool of the agents** (`phone_ai`, for Auto, Pentest and Worker). They send it a
  text and get a text back. It gets no access to the task or to commands. If the server
  needs a key, it is stored with the tool in the ARTEX database, which the agents can read.

## Central in the same module

Central is a separate personal-server project (files, media, AIs). A build with
`ARTEX_CENTRAL_ZIP` carries both in one zip, as two compartments:

- ARTEX keeps its Debian chroot and Central its Alpine one, each with its own files.
  Only `artexctl`, on the Android side, talks to Central, with a fixed list of commands.
  Nothing in the ARTEX chroot can send them.
- They share the phone's network, so ARTEX agents can still reach Central's ports on
  `127.0.0.1`. Central's panel and tools ask for a password, but Ollama has none.
- The installer disables a separate Central module and leaves its data in
  `/data/local/central`. It saves a copy of the settings and passwords, not of the
  files, in `before-artex.tgz` there. Removing this module enables the separate one
  again; it can take a second reboot to start.

In the app, the **Central** tab:

- starts, stops and opens Central;
- makes its FreeLLMAPI the main AI of ARTEX, after a test with a real tool call. The
  requests, targets included, go to the cloud providers registered there;
- chooses which tools other devices reach: on the Wi-Fi marked as home (always or for
  a limited time) and through Tailscale. The home network is recognized by the MAC
  address of its router, which a determined attacker can imitate. A change of network
  is noticed within about 10 seconds.

`ONE_HEAVY=1` (default) pauses Hermes and Minecraft while ARTEX runs, and starts them
again when it stops. Ollama stays on (Central v0.14.0), because it is small until a
model is loaded: Central unloads models when ARTEX starts and then loads only one that
fits in the free memory.

In Central's chat, the phone's model answers when the external AI fails, and **Private**
keeps a question on the phone: if the local model fails, the answer is an error. Neither
applies to ARTEX tasks. A planner request has about 15K tokens, too much for a model that
fits on this phone, so a task sends what it reads to the AI chosen for ARTEX.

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
android/build-module.sh   # needs Go, Node 22, curl, jq, zip and the packages listed in build-app.sh
```

The zip lands in `dist/android/`. Without `ARTEX_ANDROID_KEYSTORE`, the app is signed
with a throwaway key, so each new build replaces it and Magisk asks for root again. The Debian base layer, Node.js and the Playwright
packages are pinned; Debian packages come from the signed trixie repositories.

To test the scripts on a PC:

```bash
ARTEX_ANDROID_ARCH=amd64 android/build-module.sh
sudo android/test-module.sh dist/android/stage-amd64
node android/test-app.cjs
sudo unshare -n android/test-central.sh dist/android/stage-amd64   # only for a build with ARTEX_CENTRAL_ZIP
```
