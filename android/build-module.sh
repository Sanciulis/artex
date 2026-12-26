#!/usr/bin/env bash
# Builds the flashable Magisk module from this source tree.
#
#   android/build-module.sh            Build the console, the binary and the zip
#   ARTEX_SKIP_FRONTEND=1 ...          Reuse web/out from an earlier build
#   ARTEX_CENTRAL_ZIP=file.zip ...     Also bundle the Central module (v0.13.0 or newer)
#   ARTEX_ANDROID_ARCH=amd64 ...       x86-64 payload, only to test the scripts on a PC
#
# Needs Go, Node 22, curl, jq, zip and the packages listed in build-app.sh. No Docker: the Debian base is one pinned
# layer of the official image, fetched from the registry and checked by digest.
set -euo pipefail

cd "$(dirname "$0")/.."
root=$PWD
arch=${ARTEX_ANDROID_ARCH:-arm64}
version=${ARTEX_BUILD_VERSION:-v0.3.32-failsafe.3}
module_version_code=5
out=$root/dist/android
stage=$out/stage-$arch

# debian:trixie-slim. To update, copy the layer digest of each platform manifest.
case "$arch" in
  arm64) layer=sha256:9ecb652be573c707bd41b8b97f2597c2edd52a5ca421b966f5c8fc8a118ba6ed ;;
  amd64) layer=sha256:95e67d9a68c49a4851abf3fb57c4ce47e2062edebb16dd0a4bd711b40f37a13b ;;
  *) echo "unsupported architecture: $arch" >&2; exit 1 ;;
esac

for tool in go curl jq zip unzip sha256sum; do
  command -v "$tool" > /dev/null || { echo "$tool not found" >&2; exit 1; }
done

if [ "${ARTEX_SKIP_FRONTEND:-0}" != 1 ]; then
  (cd web && npm ci --ignore-scripts && NEXT_TELEMETRY_DISABLED=1 npm run build:static)
fi
[ -f web/out/index.html ] || { echo "web/out is missing; build the console first" >&2; exit 1; }
rm -rf server/webui/dist
mkdir -p server/webui/dist
cp -R web/out/. server/webui/dist/

rm -rf "$stage"
mkdir -p "$stage/payload"
cp -R android/module/. "$stage/"
rm "$stage/module.prop.in"
sed -e "s/@VERSION@/$version/" -e "s/@VERSION_CODE@/$module_version_code/" \
  android/module/module.prop.in > "$stage/module.prop"

# Central is a separate project, so its files are not in this repository. Its tree is
# used as it is, minus what only its own installer needs.
if [ -n "${ARTEX_CENTRAL_ZIP:-}" ]; then
  unzip -q "$ARTEX_CENTRAL_ZIP" -d "$stage/central"
  (cd "$stage/central" && sha256sum -c --quiet MANIFEST)
  grep -q 'exposicao' "$stage/central/central.sh" || { echo "Central is too old; use v0.13.0 or newer" >&2; exit 1; }
  sed -n 's/^version=//p' "$stage/central/module.prop" > "$stage/central/VERSION"
  rm -rf "$stage/central/META-INF" "$stage/central/system" "$stage/central/ferramentas" \
    "$stage/central/module.prop" "$stage/central/customize.sh" "$stage/central/uninstall.sh" "$stage/central/action.sh"
  (cd "$stage/central" && find . -type f ! -path ./MANIFEST -printf '%P\n' | LC_ALL=C sort | xargs -d '\n' sha256sum > MANIFEST)
  # shellcheck disable=SC2016
  printf '#!/system/bin/sh\nexec sh /data/adb/modules/artex/central/central.sh "$@"\n' > "$stage/system/bin/central"
fi

CGO_ENABLED=0 GOOS=linux GOARCH=$arch go build -trimpath -buildvcs=false -tags embedui \
  -ldflags="-s -w -buildid= -X main.version=$version" -o "$stage/payload/artex" ./cmd/artex
cp start.sh reset-password.sh "$stage/payload/"
cp -R skills "$stage/payload/skills"
android/build-app.sh "$stage/payload/artex.apk" "$version" "$module_version_code"
# Never ship a developer's local install of the skill runtime.
find "$stage/payload/skills" -name node_modules -prune -exec rm -rf {} +

base=$out/debian-${layer#sha256:}.tar.gz
if ! echo "${layer#sha256:}  $base" | sha256sum -c --status 2> /dev/null; then
  token=$(curl -fsSL 'https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/debian:pull' | jq -r .token)
  curl -fL --retry 4 -H "Authorization: Bearer $token" -o "$base" \
    "https://registry-1.docker.io/v2/library/debian/blobs/$layer"
  echo "${layer#sha256:}  $base" | sha256sum -c -
fi
cp "$base" "$stage/payload/debian.tar.gz"

# VERSION changes with anything ARTEX itself ships; RUNTIME only when the Debian
# system has to be provisioned again.
content=$(cd "$stage/payload" && find artex start.sh reset-password.sh skills -type f -print0 |
  LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-12)
echo "$version-$content" > "$stage/payload/VERSION"
cat "$stage/guest/provision.sh" skills/api-recon/scripts/package-lock.json <(echo "$layer") |
  sha256sum | cut -c1-16 > "$stage/payload/RUNTIME"

zip_file=$out/artex-magisk-$version-$arch.zip
rm -f "$zip_file"
(cd "$stage" && zip -qr -9 "$zip_file" .)
(cd "$out" && sha256sum "$(basename "$zip_file")" | tee "$(basename "$zip_file").sha256")
echo "$zip_file"
