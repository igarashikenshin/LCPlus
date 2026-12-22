#!/bin/bash
#
#  LCPlus 插件独立构建脚本
#  一键编译出适用于 LiveContainer 的 arm64 架构 .dylib 动态库及 .deb 插件包
#

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_NAME="LCPlus"
DYLIB_OUT="${SCRIPT_DIR}/${OUTPUT_NAME}.dylib"
VERSION="$(awk -F'"' '/^#define LCPLUS_VERSION / {print $2}' "${SCRIPT_DIR}/LCPlus.h")"
[[ -n "$VERSION" ]] || { echo "未找到 LCPLUS_VERSION" >&2; exit 1; }

echo "======================================================="
echo "🚀 开始构建 LiveContainer 全能应用切换器插件 (${OUTPUT_NAME})"
echo "======================================================="

# 1. 检查 Xcode / SDK 工具链
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]] && ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)"
if [[ -z "$SDK_PATH" ]]; then
    echo "❌ 未检测到 iOS SDK，请确保已安装 Xcode 且执行过 xcode-select"
    exit 1
fi
echo "📱 使用 iOS SDK: ${SDK_PATH}"

# 2. 编译 arm64 架构 .dylib (纯原生零依赖，兼容 iOS 16+)
echo "🔨 正在编译 ${OUTPUT_NAME}.dylib (arm64)..."
MAP_FLAGS=()
if [[ -n "${LCPLUS_LINK_MAP:-}" ]]; then
    MAP_FLAGS=(-Xlinker -map -Xlinker "$LCPLUS_LINK_MAP")
fi
xcrun --sdk iphoneos clang "${MAP_FLAGS[@]}" \
    -arch arm64 \
    -miphoneos-version-min=16.0 \
    -isysroot "${SDK_PATH}" \
    -fobjc-arc \
    -fblocks \
    -current_version "${VERSION}" \
    -dynamiclib \
    -fvisibility=hidden \
    -install_name "@loader_path/${OUTPUT_NAME}.dylib" \
    -framework Foundation \
    -framework UIKit \
    -framework CoreGraphics \
    -framework QuartzCore \
    -framework AVKit \
    -framework AVFoundation \
    -framework PhotosUI \
    -framework LocalAuthentication \
    -framework CoreHaptics \
    -framework ImageIO \
    -I "${SCRIPT_DIR}" \
    -I "${SCRIPT_DIR}/Grid" \
    -Oz -flto=full \
    -fobjc-msgsend-selector-stubs \
    -Wl,-objc_stubs_small \
    -ffunction-sections \
    -fdata-sections \
    -Wl,-dead_strip \
    -Wl,-S \
    -Wl,-x \
    -Wl,-no_adhoc_codesign \
    "$SCRIPT_DIR/Grid/LGSourceDetail.m" \
    "$SCRIPT_DIR/Grid/LGSourceManager.m" \
    "$SCRIPT_DIR/LCAppMetadata.m" \
    "$SCRIPT_DIR/LCAppLaunch.m" \
    -o "$DYLIB_OUT" \
    "${SCRIPT_DIR}/${OUTPUT_NAME}.m" \
    "${SCRIPT_DIR}/Grid/LGInstallSupport.m"

# 3. 符号剥离与尺寸极致优化
echo "✂️ 正在精简符号表..."
strip -x "${DYLIB_OUT}"

# 4. 代码签名（先移除任何 linker-signed 残留，避免 macOS 15+ Xcode 生成 20KB 膨胀 LC_CODE_SIGNATURE 槽位，
# 导致 LiveContainer 内置 ZSign 重签截断文件后出现 __LINKEDIT extends beyond end of file 报错）
codesign --remove-signature "${DYLIB_OUT}" 2>/dev/null || true
SIGN_ID="${SIGN_IDENTITY:-${CERT_NAME:-"-"}}"
if [[ "$SIGN_ID" != "-" ]]; then
    echo "🔏 使用指定的开发者证书执行签名 (${SIGN_ID})..."
    codesign -s "$SIGN_ID" --force "$DYLIB_OUT"
else
    echo "🔏 正在进行 Ad-Hoc 临时签名..."
    codesign -s - --force "$DYLIB_OUT"
fi

codesign --verify --verbose=2 "$DYLIB_OUT"
FILE_SIZE=$(stat -f%z "${DYLIB_OUT}" 2>/dev/null || stat -c%s "${DYLIB_OUT}" 2>/dev/null || echo "未知")
echo "✅ ${OUTPUT_NAME}.dylib 构建成功！"
echo "📦 文件路径: ${DYLIB_OUT}"
echo "📏 文件大小: $((FILE_SIZE / 1024)) KB (${FILE_SIZE} bytes)"

# 5. 生成配套注入配置文件 .plist
cat <<EOF > "${SCRIPT_DIR}/${OUTPUT_NAME}.plist"
{
    Filter = {
        Mode = "Any";
        Bundles = (
            "com.apple.UIKit"
        );
    };
}
EOF

# 6. 打包为标准 .deb 越狱/容器插件包 (优先使用 dpkg-deb，无工具链时自动采用纯原生物理封装)
DEB_FILE="${SCRIPT_DIR}/${OUTPUT_NAME}_${VERSION}_iphoneos-arm.deb"
echo "📦 正在打包为 .deb 插件包..."

CONTROL=$(cat <<EOF
Package: cn.oily.lcplus
Name: LCPlus
Version: ${VERSION}
Architecture: iphoneos-arm
Description: LiveContainer 应用网格、侧边栏与应用源管理插件
Maintainer: Oily
Author: Oily
Section: Tweaks
Depends: mobilesubstrate (>= 0.9.5000)
EOF
)

if command -v dpkg-deb >/dev/null 2>&1; then
    DEB_DIR="$(mktemp -d)"
    trap 'rm -rf "$DEB_DIR"' EXIT
    mkdir -p "$DEB_DIR/DEBIAN" "$DEB_DIR/Library/MobileSubstrate/DynamicLibraries"
    printf '%s\n' "$CONTROL" > "$DEB_DIR/DEBIAN/control"
    cp -f "${DYLIB_OUT}" "${DEB_DIR}/Library/MobileSubstrate/DynamicLibraries/"
    cp -f "${SCRIPT_DIR}/${OUTPUT_NAME}.plist" "${DEB_DIR}/Library/MobileSubstrate/DynamicLibraries/"

    dpkg-deb -b -Zxz "${DEB_DIR}" "${DEB_FILE}" >/dev/null 2>&1 || \
    dpkg-deb -b "${DEB_DIR}" "${DEB_FILE}"
else
    python3 - "$DEB_FILE" "$DYLIB_OUT" "$SCRIPT_DIR/$OUTPUT_NAME.plist" "$CONTROL" <<'PYTHON'
import io, sys, tarfile
from pathlib import Path

_, output, dylib, plist, control = sys.argv

def archive(files):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode='w:gz', format=tarfile.GNU_FORMAT) as tar:
        for name, data, mode in files:
            entry = tarfile.TarInfo(name)
            entry.size, entry.mode = len(data), mode
            tar.addfile(entry, io.BytesIO(data))
    return buf.getvalue()

prefix = './Library/MobileSubstrate/DynamicLibraries/'
payload = [(prefix + path.name, path.read_bytes(), mode)
           for path, mode in [(Path(dylib), 0o755), (Path(plist), 0o644)]]
entries = [('debian-binary', b'2.0\n'),
           ('control.tar.gz', archive([('./control', (control+'\n').encode(), 0o644)])),
           ('data.tar.gz', archive(payload))]
with open(output, 'wb') as f:
    f.write(b'!<arch>\n')
    for name, data in entries:
        f.write(f'{name:<16}{0:<12}{0:<6}{0:<6}{100644:<8}{len(data):<10}`\n'.encode('ascii'))
        f.write(data)
        if len(data) % 2:
            f.write(b'\n')
PYTHON
fi

DEB_SIZE=$(stat -f%z "${DEB_FILE}" 2>/dev/null || echo "0")
echo "🎉 .deb 插件包已生成: ${DEB_FILE} ($((DEB_SIZE / 1024)) KB)"

# 7. 打包为一键导入的 .zip 压缩包 (包含 .dylib 与配套 .plist)
ZIP_FILE="${SCRIPT_DIR}/${OUTPUT_NAME}.zip"
echo "📦 正在打包为 .zip 插件压缩包..."
# Always replace the archive. zip -FS may reuse same-size entries within a timestamp tick.
ZIP_TEMP="$(mktemp -d)"
trap 'rm -rf "$ZIP_TEMP"' EXIT
(cd "${SCRIPT_DIR}" && zip -q -9 "$ZIP_TEMP/package.zip" "${OUTPUT_NAME}.dylib" "${OUTPUT_NAME}.plist")
unzip -p "$ZIP_TEMP/package.zip" "${OUTPUT_NAME}.dylib" | cmp - "$DYLIB_OUT"
mv -f "$ZIP_TEMP/package.zip" "$ZIP_FILE"
ZIP_SIZE=$(stat -f%z "${ZIP_FILE}" 2>/dev/null || echo "0")
echo "🎉 .zip 插件包已生成: ${ZIP_FILE} ($((ZIP_SIZE / 1024)) KB)"

# 8. 同步至工程 Frameworks 目录供整体 IPA 打包（若存在上级工程目录）
if [[ -d "${SCRIPT_DIR}/../../Frameworks" ]]; then
    cp -f "${DYLIB_OUT}" "${SCRIPT_DIR}/../../Frameworks/"
    cp -f "${SCRIPT_DIR}/${OUTPUT_NAME}.plist" "${SCRIPT_DIR}/../../Frameworks/"
else
    echo "⏭️ 未找到 ${SCRIPT_DIR}/../../Frameworks，跳过工程同步"
fi

echo "======================================================="
echo "💡 插件产物一览："
echo "1. 动态库文件: ${DYLIB_OUT}"
echo "2. 配置文件:   ${SCRIPT_DIR}/${OUTPUT_NAME}.plist"
echo "3. 越狱deb包:  ${DEB_FILE}"
echo "4. 通用zip包:  ${ZIP_FILE}"
echo ""
echo "导入指引："
echo "• 在 LiveContainer「插件管理」直接导入 .deb、.zip 或 .dylib 即可安装！"
echo "======================================================="
