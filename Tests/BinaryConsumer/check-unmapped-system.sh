#!/bin/bash
set -eu
if [[ $# -ne 2 ]]; then
    echo "Usage: $0 <directory containing PVRemoteLibrary.framework> <directory containing PVSystems.framework>" >&2
    exit 2
fi
remote=$(cd "$1" && pwd)
systems=$(cd "$2" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc "$(dirname "$0")/UnmappedSystem.swift" \
    -module-cache-path "$scratch/modules" \
    -F "$remote" -F "$systems" \
    -Xlinker -rpath -Xlinker "$remote" -Xlinker -rpath -Xlinker "$systems" \
    -o "$scratch/consumer"
"$scratch/consumer"
