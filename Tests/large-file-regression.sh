#!/bin/bash
# Sparse multi-gigabyte fixtures only; the adapter writes a tiny placeholder archive.
set -euo pipefail
project="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d -t sevenz_large_tests)"
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"

cat > adapter <<'SH'
#!/bin/bash
set -eu
action=$1
shift
literal=0
while [[ "$1" != "--" ]]; do
  if [[ "$1" == "-spd" ]]; then literal=1; fi
  shift
done
[[ "$literal" == 1 ]] || exit 7
shift
case "$action" in
  l) echo 'Size = 32' ;;
  a)
    printf 'placeholder-7z' > "$1"
    sleep 1 ;;
  t) exit 0 ;;
  *) exit 2 ;;
esac
SH
chmod +x adapter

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
    "$project/Sources/App/TaskRuntime.swift" "$project/Sources/App/CompressionPolicy.swift" "$project/Sources/App/StagingCloner.swift" \
    "$project/Sources/App/MemoryWorkspace.swift" "$project/Sources/App/MemoryReadback.swift" "$project/Sources/App/CompressionEngine.swift" "$project/Tests/LargeFileRegression.swift" -o tests
./tests
