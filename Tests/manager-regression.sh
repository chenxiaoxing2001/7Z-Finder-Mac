#!/bin/bash
# Build only a disposable 7zz stand-in. No installed app, 7zz or user config is used.
set -euo pipefail
project="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d -t sevenz_manager_tests)"
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"
mkdir -p 7Z build fixture
cat > fixture/standin.c <<'EOF'
#include <stdio.h>
int main(void) {
#ifdef FAIL
    puts("7-Zip (z) 26.06 (arm64)");
    return 7;
#elif BAD
    puts("something unrelated 1.0");
    return 0;
#else
    for (int i = 0; i < 50000; ++i) {
        fputs("abc\n", stdout);
        fputs("def\n", stderr);
    }
    puts("7-Zip (z) 26.06 (arm64) : Copyright (c)");
    return 0;
#endif
}
EOF
for variant in GOOD BAD FAIL; do
    mkdir -p "fixture/$variant"
    xcrun clang "-D$variant" fixture/standin.c -o "fixture/$variant/7zz"
    codesign --sign - --force --identifier 7zz "fixture/$variant/7zz"
done
ln -s GOOD/7zz fixture/7zz
export COPYFILE_DISABLE=1
/usr/bin/tar -cJf 7Z/test.xz -C fixture/GOOD 7zz
mkdir -p "fixture/中文 子目录"
cp fixture/GOOD/7zz "fixture/中文 子目录/7zz"
/usr/bin/tar -cJf fixture/子目录.tar.xz -C fixture "中文 子目录/7zz"
/usr/bin/compression_tool -encode -a lzma -i fixture/GOOD/7zz -o fixture/single.xz
touch fixture/padding-entry-for-an-oversized-directory
awk 'BEGIN {for(i=0;i<4096;i++)print "fixture/padding-entry-for-an-oversized-directory"}' > listing
/usr/bin/tar -cJf fixture/大目录.tar.xz -T listing fixture/GOOD/7zz

# Only the config model is needed. The test provides a separate AppConstants so
# even a production path change can never cause writes to Application Support.
sed -n '/^public struct AppConfig:/,/^}/p' "$project/Sources/Shared/Models.swift" > ConfigSnippet
{ echo "import Foundation"; cat ConfigSnippet; } > TestModel.swift
set -- -target "$(uname -m)-apple-macosx15.0" -module-cache-path "$scratch/modules"
swift_headers="/Library/Developer/CommandLineTools/usr/include/swift"
if [[ -f "$swift_headers/module.modulemap" && -f "$swift_headers/bridging.modulemap" ]]; then
    touch empty.modulemap
    cat > overlay.yaml <<'EOF'
{"version":0,"overlay-relative":true,"roots":[{"name":"/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap","type":"file","external-contents":"empty.modulemap"}]}
EOF
    set -- "$@" -vfsoverlay "$scratch/overlay.yaml" -Xcc -ivfsoverlay -Xcc "$scratch/overlay.yaml"
fi
xcrun swiftc "$@" TestModel.swift "$project/Sources/Shared/ConfigStore.swift" \
  "$project/Sources/App/SevenZipManager.swift" "$project/Tests/ManagerRegression.swift" -o build/tests
./build/tests
