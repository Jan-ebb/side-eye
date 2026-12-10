#!/bin/bash
# Builds the release download: a universal Side Eye.app, zipped, with its checksum. The app carries
# llama.cpp's server. That is downloaded from the llama-server-<commit> pre-release the llama-server
# workflow publishes, and checked against the checksum below; if it can't be had, or the pinned
# commit in Scripts/llama-server.sh has changed, it is built here instead, which needs cmake and
# takes most of ten minutes. After changing the commit, run the workflow and pin its checksum here.
#
#   ./Scripts/release.sh
#
# The app is signed with Side Eye's own certificate when SIDE_EYE_SIGNING_P12 is set (see
# Scripts/signing.sh and package.sh), else ad-hoc. Either way it is not notarized, so people install
# it with install.sh: an app that arrives through a browser instead is blocked by macOS.
set -euo pipefail

project="$(cd "$(dirname "$0")/.." && pwd)"
version="$(tr -d '[:space:]' < "$project/VERSION")"
out="$project/dist"
zip="$out/SideEye-$version.zip"
llama_commit="b29c606e28a01b1bc8c1351026a0fa6e616bf6c4"
llama_sha256="c77ff6346414cad8295a60619b34f3e9573ea557a183f80c24af5089047cc6f0"

rm -rf "$out"
mkdir -p "$out"
server="$out/llama-server"
prebuilt="https://github.com/Jan-ebb/side-eye/releases/download/llama-server-${llama_commit:0:12}/llama-server"
if ! /usr/bin/grep -q "^commit=\"$llama_commit\"$" "$project/Scripts/llama-server.sh"; then
  echo "Scripts/llama-server.sh pins another llama.cpp commit: building its server" >&2
  SIDE_EYE_UNIVERSAL=1 "$project/Scripts/llama-server.sh" "$server" > /dev/null
elif /usr/bin/curl -fsSL --retry 3 "$prebuilt" -o "$server" &&
  printf '%s  %s\n' "$llama_sha256" "$server" | /usr/bin/shasum -a 256 -c > /dev/null; then
  /bin/chmod 755 "$server"
  echo "llama-server: the prebuilt one for ${llama_commit:0:12}, checksum matches" >&2
else
  echo "The prebuilt llama-server could not be fetched or did not match its checksum: building it" >&2
  rm -f "$server"
  SIDE_EYE_UNIVERSAL=1 "$project/Scripts/llama-server.sh" "$server" > /dev/null
fi
SIDE_EYE_UNIVERSAL=1 SIDE_EYE_LLAMA_SERVER="$server" "$project/Scripts/package.sh" "$out/Side Eye.app" > /dev/null
rm "$server"

/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$out/Side Eye.app" "$zip"

/usr/bin/shasum -a 256 "$zip" | /usr/bin/awk '{print $1}' > "$zip.sha256"
echo "$zip"
echo "sha256 $(cat "$zip.sha256")"
/usr/bin/lipo -archs "$out/Side Eye.app/Contents/MacOS/SideEye"
