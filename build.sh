#!/bin/bash
set -euo pipefail

REGISTER=0
if [[ $# -eq 1 && $1 == --register ]]; then
    REGISTER=1
elif [[ $# -ne 0 ]]; then
    echo "用法: $0 [--register]" >&2
    exit 64
fi

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="7Z右键挂载器"
FINAL_APP="${PROJECT_DIR}/${APP_NAME}.app"
RESOURCE_SOURCE="${PROJECT_DIR}/Resources"
TARGET="$(uname -m)-apple-macosx14.0"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"

# Stage on the destination volume. Only a complete, verified app can replace the old one.
TMP_BUILD="$(mktemp -d "${PROJECT_DIR}/.7zmounter-build.XXXXXXXX")"
trap 'rm -rf "${TMP_BUILD}"' EXIT
APP_BUNDLE="${TMP_BUILD}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
EXT_BUNDLE="${CONTENTS_DIR}/PlugIns/7ZFinderExtension.appex"
EXT_CONTENTS="${EXT_BUNDLE}/Contents"
mkdir -p "${CONTENTS_DIR}/MacOS" "${RESOURCES_DIR}" "${EXT_CONTENTS}/MacOS"

# Keep this array non-empty on macOS Bash 3.2 with set -u.
SWIFT_FLAGS=(-O -sdk "${SDK_PATH}" -target "${TARGET}" -module-cache-path "${TMP_BUILD}/ModuleCache")
SWIFT_INCLUDE="/Library/Developer/CommandLineTools/usr/include/swift"
if [[ -f "${SWIFT_INCLUDE}/module.modulemap" && -f "${SWIFT_INCLUDE}/bridging.modulemap" ]]; then
    # Shadow a stale CLT module map without changing system files.
    touch "${TMP_BUILD}/empty.modulemap"
    cat > "${TMP_BUILD}/vfs_overlay.yaml" <<'EOF'
{
  "version": 0,
  "overlay-relative": true,
  "roots": [{
    "name": "/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap",
    "type": "file",
    "external-contents": "empty.modulemap"
  }]
}
EOF
    SWIFT_FLAGS+=(-vfsoverlay "${TMP_BUILD}/vfs_overlay.yaml" -Xcc -ivfsoverlay -Xcc "${TMP_BUILD}/vfs_overlay.yaml")
fi

echo "==> 1/5 准备应用信息和图标..."
plutil -lint "${RESOURCE_SOURCE}/"*.plist
cp -X "${RESOURCE_SOURCE}/AppInfo.plist" "${CONTENTS_DIR}/Info.plist"
cp -X "${RESOURCE_SOURCE}/ExtensionInfo.plist" "${EXT_CONTENTS}/Info.plist"
# The main plist is authoritative. Never allow different app and extension versions.
for key in CFBundleShortVersionString CFBundleVersion; do
    value="$(plutil -extract "${key}" raw "${CONTENTS_DIR}/Info.plist")"
    plutil -replace "${key}" -string "${value}" "${EXT_CONTENTS}/Info.plist"
done

swiftc "${SWIFT_FLAGS[@]}" -framework AppKit -framework Foundation \
  "${RESOURCE_SOURCE}/generate_icon.swift" -o "${TMP_BUILD}/gen_icon"
for icon in AppIcon 7zDocIcon; do
    if [[ -f "${RESOURCE_SOURCE}/${icon}Master.png" ]]; then
        "${TMP_BUILD}/gen_icon" "${RESOURCES_DIR}/${icon}.icns" "${RESOURCE_SOURCE}/${icon}Master.png"
    else
        cp -X "${RESOURCE_SOURCE}/${icon}.icns" "${RESOURCES_DIR}/${icon}.icns"
    fi
done

for arch in arm64 x86_64; do
    SWIFT_FLAGS[4]="$arch-apple-macosx14.0"
    echo "==> 2/5 编译主应用 ($arch)..."
    swiftc "${SWIFT_FLAGS[@]}" \
      -module-name SevenZMounter \
      -framework AppKit -framework SwiftUI -framework ApplicationServices \
      -framework CoreGraphics -framework ServiceManagement -framework UniformTypeIdentifiers \
      "${PROJECT_DIR}/Sources/Shared/"*.swift "${PROJECT_DIR}/Sources/App/"*.swift \
      -o "$TMP_BUILD/main-$arch"

    echo "==> 3/5 编译访达一级右键扩展 ($arch)..."
    swiftc "${SWIFT_FLAGS[@]}" \
      -module-name FinderSyncExt -application-extension \
      -Xlinker -e -Xlinker _NSExtensionMain \
      -framework Cocoa -framework FinderSync \
      "${PROJECT_DIR}/Sources/Shared/"*.swift "${PROJECT_DIR}/Sources/FinderSync/"*.swift \
      -o "$TMP_BUILD/finder-$arch"
done
xcrun lipo -create "$TMP_BUILD/main-arm64" "$TMP_BUILD/main-x86_64" -output "$CONTENTS_DIR/MacOS/$APP_NAME"
xcrun lipo -create "$TMP_BUILD/finder-arm64" "$TMP_BUILD/finder-x86_64" -output "$EXT_CONTENTS/MacOS/7ZFinderExtension"

echo "==> 4/5 进行本地 ad-hoc 签名并校验..."
codesign --force --sign - --entitlements "${RESOURCE_SOURCE}/ExtensionEntitlements.plist" "${EXT_BUNDLE}"
codesign --force --sign - --entitlements "${RESOURCE_SOURCE}/entitlements.plist" "${APP_BUNDLE}"
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

echo "==> 5/5 发布已验证的应用..."
# A plain mv can nest one .app inside another. Darwin can atomically exchange directories.
xcrun clang -isysroot "${SDK_PATH}" -x c - -o "${TMP_BUILD}/publish" <<'EOF'
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
    if (argc != 4) return 64;
    unsigned int flags = strcmp(argv[3], "swap") == 0 ? RENAME_SWAP : RENAME_EXCL;
    if (renamex_np(argv[1], argv[2], flags) == 0) return 0;
    perror("无法原子发布应用，原路径未变更");
    return 1;
}
EOF
mode=create
if [[ -e "${FINAL_APP}" || -L "${FINAL_APP}" ]]; then
    if [[ -L "${FINAL_APP}" || ! -d "${FINAL_APP}" ]] ||
       [[ "$(plutil -extract CFBundleIdentifier raw "${FINAL_APP}/Contents/Info.plist")" != \
          "$(plutil -extract CFBundleIdentifier raw "${CONTENTS_DIR}/Info.plist")" ]]; then
        echo "目标不是本项目的应用，保留原文件并停止构建。" >&2
        exit 1
    fi
    mode=swap
fi
"${TMP_BUILD}/publish" "${APP_BUNDLE}" "${FINAL_APP}" "${mode}"
echo "==> 构建完成: ${FINAL_APP}"

if [[ "${REGISTER}" == 1 ]]; then
    echo "==> 注册应用和扩展，保留系统的启用状态..."
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "${FINAL_APP}"
    /usr/bin/pluginkit -a "${FINAL_APP}/Contents/PlugIns/7ZFinderExtension.appex"
fi
