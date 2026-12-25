#!/bin/bash
# Uses only generated fixtures, a tar-backed test adapter and an in-memory fake Trash.
set -euo pipefail
project="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d -t sevenz_engine_tests)"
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
    if [[ "$1" == */stall/* ]]; then exec /bin/sleep 20; fi
    if [[ "$1" == */incomplete/* ]]; then
      /usr/bin/tar -cf "$1" --format 7zip -- "$2/first.txt"
    else
      /usr/bin/tar -cf "$1" --format 7zip -- "$2"
    fi ;;
  t)
    if [[ "$1" == */broken/* ]]; then echo 'verification failed' >&2; exit 2; fi
    if [[ "$1" == */verbose/* ]]; then
        /usr/bin/yes 'drain output' | /usr/bin/head -c 300000 >&2
    fi
    /usr/bin/tar -xOf "$1" >/dev/null ;;
  x)
    if [[ "$1" == */restricted/* ]]; then echo 'Dangerous link' >&2; exit 2; fi
    /usr/bin/tar -xf "$1" ;;
  *) exit 2 ;;
esac
SH
chmod +x adapter

set -- -target "$(uname -m)-apple-macosx15.0" -module-cache-path "$scratch/modules"
swift_headers="/Library/Developer/CommandLineTools/usr/include/swift"
if [[ -f "$swift_headers/module.modulemap" && -f "$swift_headers/bridging.modulemap" ]]; then
    touch empty.modulemap
    cat > overlay.yaml <<EOF
{"version":0,"roots":[{"name":"$swift_headers/module.modulemap","type":"file","external-contents":"$scratch/empty.modulemap"}]}
EOF
    set -- "$@" -vfsoverlay "$scratch/overlay.yaml" -Xcc -ivfsoverlay -Xcc "$scratch/overlay.yaml"
fi
xcrun swiftc "$@" "$project/Sources/Shared/Models.swift" \
  "$project/Sources/App/TaskRuntime.swift" "$project/Sources/App/CompressionPolicy.swift" "$project/Sources/App/StagingCloner.swift" "$project/Sources/App/CompressionEngine.swift" "$project/Tests/EngineRegression.swift" -o tests
./tests
