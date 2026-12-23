#!/bin/bash
set -euo pipefail
project="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d -t sevenz_log_tests)"
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"
flags=(-target "$(uname -m)-apple-macosx15.0" -module-cache-path "$scratch/modules")
swift_headers=/Library/Developer/CommandLineTools/usr/include/swift
if [[ -f "$swift_headers/module.modulemap" && -f "$swift_headers/bridging.modulemap" ]]; then
    touch empty.modulemap
    cat > overlay.yaml <<'JSON'
{"version":0,"overlay-relative":true,"roots":[{"name":"/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap","type":"file","external-contents":"empty.modulemap"}]}
JSON
    flags+=(-vfsoverlay "$scratch/overlay.yaml" -Xcc -ivfsoverlay -Xcc "$scratch/overlay.yaml")
fi
xcrun swiftc "${flags[@]}" "$project/Sources/Shared/Models.swift" \
    "$project/Sources/App/AppLog.swift" "$project/Tests/LogRegression.swift" -o tests
./tests
