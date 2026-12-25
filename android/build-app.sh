#!/usr/bin/env bash
# Builds the companion app without Gradle or Google's SDK, from distribution
# packages. On Debian or Ubuntu:
#   apt install default-jdk-headless aapt apksigner zipalign dalvik-exchange libandroid-23-java
#
#   android/build-app.sh OUTPUT.apk VERSION VERSION_CODE
#
# ARTEX_ANDROID_KEYSTORE (with ARTEX_ANDROID_KEYSTORE_PASSWORD) signs with your own
# key. Otherwise a throwaway key is used, and the module replaces the installed app
# instead of updating it, so Magisk asks for root again.
set -euo pipefail

output=$(realpath -m "$1") version=$2 version_code=$3
cd "$(dirname "$0")/app"
android_jar=${ANDROID_JAR:-/usr/lib/android-sdk/platforms/android-23/android.jar}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/gen" "$work/classes"
sed -e "s/@VERSION@/$version/" -e "s/@VERSION_CODE@/$version_code/" AndroidManifest.xml > "$work/AndroidManifest.xml"
aapt package -f -m -J "$work/gen" -M "$work/AndroidManifest.xml" -S res -A assets -I "$android_jar" -F "$work/app.apk"
find src "$work/gen" -name '*.java' > "$work/sources"
javac -nowarn -Xlint:-options -source 8 -target 8 -bootclasspath "$android_jar" -d "$work/classes" "@$work/sources"
dalvik-exchange --dex --min-sdk-version=26 --output="$work/classes.dex" "$work/classes"
(cd "$work" && aapt add app.apk classes.dex > /dev/null)
zipalign -f 4 "$work/app.apk" "$work/aligned.apk"

keystore=${ARTEX_ANDROID_KEYSTORE:-}
export KEYSTORE_PASSWORD=${ARTEX_ANDROID_KEYSTORE_PASSWORD:-throwaway}
if [ -z "$keystore" ]; then
  keystore=$work/key.p12
  keytool -genkeypair -keystore "$keystore" -storetype PKCS12 -storepass:env KEYSTORE_PASSWORD \
    -alias artex -keyalg RSA -keysize 3072 -validity 10000 -dname CN=artex 2> /dev/null
fi
apksigner sign --ks "$keystore" --ks-pass env:KEYSTORE_PASSWORD --out "$output" "$work/aligned.apk"
apksigner verify --min-sdk-version 26 "$output"
echo "$output"
