#!/bin/bash
# Runs once inside the new chroot (artex-guest) and installs what
# Dockerfile.safe installs, plus PostgreSQL. Safe to run again after a failure.
set -euo pipefail

NODE_VERSION=22.23.2
PLAYWRIGHT_MCP_VERSION=0.0.85
PLAYWRIGHT_CLI_VERSION=0.1.24
PLAYWRIGHT_VERSION=1.65.0

case "$(dpkg --print-architecture)" in
  arm64) node_arch=arm64 node_sha=fff4078c5def658577f92c88db7db3bc0072924bfb93fe52c1e744a54e94abb8 ;;
  amd64) node_arch=x64 node_sha=d60acfe00a2932254bb0ad20e01b0d74397a0875595de719654b214f4b03f307 ;;
  *) echo "unsupported architecture" >&2; exit 1 ;;
esac

exec 3<&-  # the settings are only for run.sh
export DEBIAN_FRONTEND=noninteractive
export PLAYWRIGHT_BROWSERS_PATH=/ms-playwright
step() { echo; echo "== $*"; }

# There is no init system here, and packages must not start their own services.
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
chmod 755 /usr/sbin/policy-rc.d
# Android kernels may deny sockets to apt's sandbox user.
echo 'APT::Sandbox::User "root";' > /etc/apt/apt.conf.d/90artex
echo 'Acquire::Retries "5";' >> /etc/apt/apt.conf.d/90artex
mkdir -p /etc/postgresql-common
grep -qs '^create_main_cluster = false' /etc/postgresql-common/createcluster.conf ||
  echo 'create_main_cluster = false' >> /etc/postgresql-common/createcluster.conf

step "1/5 Debian packages"
dpkg --configure -a
apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates ripgrep curl wget vim-tiny git jq unzip xz-utils tzdata binutils procps \
  dnsutils iputils-ping netcat-openbsd inetutils-telnet whois nmap python3 python3-venv python3-pip \
  postgresql postgresql-contrib util-linux

step "2/5 Node.js $NODE_VERSION"
if [ "$(/usr/local/bin/node --version 2>/dev/null || true)" != "v$NODE_VERSION" ]; then
  tarball=/var/tmp/node.tar.xz
  curl -fL --retry 5 -o "$tarball" "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-linux-$node_arch.tar.xz"
  echo "$node_sha  $tarball" | sha256sum -c -
  tar -xJf "$tarball" -C /usr/local --strip-components=1 --no-same-owner
  rm -f "$tarball"
fi
node --version

step "3/5 Playwright"
npm install -g --ignore-scripts --registry=https://registry.npmjs.org/ \
  "@playwright/mcp@$PLAYWRIGHT_MCP_VERSION" "@playwright/cli@$PLAYWRIGHT_CLI_VERSION" "playwright@$PLAYWRIGHT_VERSION"

step "4/5 Chromium"
playwright install --with-deps chromium
for pw in /usr/local/lib/node_modules/@playwright/*/node_modules/playwright/cli.js; do
  if [ -f "$pw" ]; then node "$pw" install chromium; fi
done
chrome=$(find /ms-playwright -path '*/chrome-linux*/chrome' -type f | head -n 1)
test -n "$chrome"
ln -sf "$chrome" /usr/bin/chromium
ln -sf "$chrome" /usr/bin/chromium-browser

step "5/5 api-recon runtime"
cd /opt/api-recon-runtime
jq -e '[.packages[].resolved? // empty] | all(startswith("https://registry.npmjs.org/"))' package-lock.json > /dev/null
npm ci --ignore-scripts

mkdir -p /app/.playwright
printf '%s\n' '{"browser":{"browserName":"chromium","launchOptions":{"args":["--no-sandbox"]}}}' > /app/.playwright/cli.config.json
npm cache clean --force > /dev/null 2>&1
apt-get clean

# Report problems with the optional parts without blocking the console.
step "Checks"
"$(echo /usr/lib/postgresql/*/bin/postgres)" --version
nmap -sS -p 8787 127.0.0.1 > /dev/null 2>&1 && echo "nmap: ok" || echo "WARNING: nmap raw scans do not work here"
if timeout 90 chromium --headless --no-sandbox --disable-gpu --dump-dom 'data:text/html,<p>artex-ok</p>' 2>/dev/null | grep -q artex-ok; then
  echo "chromium: ok"
else
  echo "WARNING: Chromium did not start here; browser tools will not work"
fi
