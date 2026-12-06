#!/bin/bash
set -euo pipefail

IB_DIR="${1:-}"
DT_INPUT="${2:-}"

if [ -z "$IB_DIR" ] || [ ! -d "$IB_DIR" ] || [ ! -f "$DT_INPUT" ]; then
    echo "Usage: $0 <ImageBuilder_Directory> <XR30_DTSO_OR_MERGED_DTB>"
    exit 1
fi

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DT_INPUT="$(cd "$(dirname "$DT_INPUT")" && pwd)/$(basename "$DT_INPUT")"
cd "$IB_DIR"

# 1. 合并 XR30 增量设备树，仅覆写基底 image-*rax3000m.dtb（绝不覆写 .dtbo 槽位）
KDIR=$(find build_dir -type d -name "linux-mediatek_filogic" | head -n 1)
BASE_DTB=$(find "${KDIR:?Kernel build_dir not found}" -name "image-*rax3000m.dtb" | head -n 1)
NAND_DTBO=$(find "$KDIR" -name "image-*rax3000m-nand.dtbo" | head -n 1)
: "${BASE_DTB:?Base DTB not found in $KDIR}" "${NAND_DTBO:?NAND DTBO not found in $KDIR}"

if [[ "$DT_INPUT" == *.dtb ]]; then
    cp "$DT_INPUT" "$BASE_DTB"
else
    dtc -@ -I dts -O dtb -o /tmp/xr30.dtbo "$DT_INPUT"
    fdtoverlay -i "$BASE_DTB" -o /tmp/xr30-nand.dtb "$NAND_DTBO" /tmp/xr30.dtbo
    cp /tmp/xr30-nand.dtb "$BASE_DTB"
fi
echo "Injected XR30 DTB into $BASE_DTB"

# 2. 精确锚定 cmcc_rax3000m，注入 SUPPORTED_DEVICES 避免 sysupgrade 校验拦截
for mk in $(find target/linux/mediatek/image -name "*.mk" 2>/dev/null || find . -name "*.mk"); do
    if grep -qx "define Device/cmcc_rax3000m" "$mk"; then
        sed -i '/^define Device\/cmcc_rax3000m$/a \  SUPPORTED_DEVICES += cmcc,xr30 cmcc,xr30-nand' "$mk"
        echo "Hooked SUPPORTED_DEVICES in $mk"
    fi
done

# 3. 从 ImageBuilder 本地同源 base-files 提取 02_network / platform.sh 并注入 XR30 匹配项
if [ -d etc/apk/keys ]; then
    KEYS_DIR="etc/apk/keys"
elif [ -d keys ]; then
    KEYS_DIR="keys"
else
    KEYS_DIR="etc/apk/keys"
    mkdir -p "$KEYS_DIR"
fi

APK_BIN=$(find staging_dir/host/bin -maxdepth 1 -name "apk" -type f | head -n 1)
: "${APK_BIN:?Host apk binary not found in staging_dir/host/bin}"

BASE_FILES_APK=$(find packages staging_dir/packages -name "base-files-*.apk" 2>/dev/null | head -n 1 || true)
if [ -z "$BASE_FILES_APK" ]; then
    "$APK_BIN" --repositories-file repositories --keys-dir "$KEYS_DIR" fetch -o /tmp base-files
    BASE_FILES_APK=$(find /tmp -maxdepth 1 -name "base-files-*.apk" | head -n 1)
fi
: "${BASE_FILES_APK:?base-files-*.apk not found}"

rm -rf /tmp/base-files
"$APK_BIN" extract --allow-untrusted --destination /tmp/base-files "$BASE_FILES_APK"

mkdir -p "$REPO_DIR/files/etc/board.d" "$REPO_DIR/files/lib/upgrade"
for rel in etc/board.d/02_network lib/upgrade/platform.sh; do
    awk '{print} /cmcc,rax3000m\|\\/{print "\tcmcc,xr30*|\\"}' "/tmp/base-files/$rel" > "$REPO_DIR/files/$rel"
    chmod +x "$REPO_DIR/files/$rel"
done

XR30_HOOKS=$(grep -c 'cmcc,xr30' "$REPO_DIR/files/etc/board.d/02_network" "$REPO_DIR/files/lib/upgrade/platform.sh" | awk -F: '{s+=$2} END{print s}')
if [ "$XR30_HOOKS" -ne 4 ]; then
    echo "Error: expected 4 XR30 hooks (1x 02_network, 3x platform.sh), got $XR30_HOOKS"
    exit 1
fi
echo "Injected $XR30_HOOKS XR30 hooks from local $(basename "$BASE_FILES_APK")"

# 4. 注册仓库固定的 Nikki 公钥与 packages.adb 源到 ImageBuilder，由 apk 原生解析与验签
cp "$REPO_DIR/files/etc/apk/keys/nikki.pem" "$KEYS_DIR/nikki.pem"
NIKKI_FEED="https://nikkinikki.pages.dev/SNAPSHOT/aarch64_cortex-a53/nikki/packages.adb"
grep -qxF "$NIKKI_FEED" repositories || echo "$NIKKI_FEED" >> repositories
