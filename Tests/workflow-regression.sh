#!/bin/bash
set -euo pipefail
project="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d -t sevenz_workflow_tests)"
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"
flags=(-target "$(uname -m)-apple-macosx15.0" -module-cache-path "$scratch/modules")
swift_headers=/Library/Developer/CommandLineTools/usr/include/swift
if [[ -f "$swift_headers/module.modulemap" && -f "$swift_headers/bridging.modulemap" ]]; then
    touch empty.modulemap
    cat > overlay.yaml <<'EOF'
{"version":0,"overlay-relative":true,"roots":[{"name":"/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap","type":"file","external-contents":"empty.modulemap"}]}
EOF
    flags+=(-vfsoverlay "$scratch/overlay.yaml" -Xcc -ivfsoverlay -Xcc "$scratch/overlay.yaml")
fi
xcrun swiftc "${flags[@]}" "$project"/Sources/Shared/*.swift \
    "$project"/Sources/App/{JobTracker,ProgressDisplay,CompressionPolicy,StagingCloner,TaskRuntime,MemoryWorkspace,MemoryReadback,CompressionEngine,SevenZipManager,PasswordQueue}.swift \
    "$project/Tests/WorkflowRegression.swift" "$project/Tests/PasswordRegression.swift" "$project/Tests/ArchiveRegression.swift" -o tests
./tests "$@"
