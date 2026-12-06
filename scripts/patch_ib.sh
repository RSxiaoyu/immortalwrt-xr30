#!/bin/bash
set -euo pipefail

IB_DIR="${1:-}"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DTSO="${2:-$REPO_DIR/dts/mt7981b-cmcc-xr30-nand.dtso}"

if [ -z "$IB_DIR" ] || [ ! -d "$IB_DIR" ] \vert{}\vert{} [ ! -f "$DTSO" ]; then
    echo "Usage: $0 <ImageBuilder_Directory> [XR30_DTSO]"
    exit 1
fi

DTSO="$(cd "$(dirname "$DTSO")" && pwd)/$(basename "$DTSO")"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cd "$IB_DIR"

# 1. 合并 XR30 增量设备树，仅覆写基底 image-*rax3000m.dtb（绝不覆写 .dtbo 槽位）
KDIR="$(find build_dir -type d -name 'linux-mediatek_filogic' | head -n 1)"
BASE_DTB="$(find "${KDIR:?Kernel build_dir not found}" -name 'image-*rax3000m.dtb' | head -n 1)"
NAND_DTBO="$(find "$KDIR" -name 'image-*rax3000m-nand.dtbo' | head -n 1)"
: "${BASE_DTB:?Base DTB not found in$KDIR}" "${NAND_DTBO:?NAND DTBO not found in$KDIR}"

[ -f "$BASE_DTB.orig" ] || cp "$BASE_DTB" "$BASE_DTB.orig"
dtc -@ -I dts -O dtb -o "$TMP_DIR/xr30.dtbo" "$DTSO"
fdtoverlay -i "$BASE_DTB.orig" -o "$TMP_DIR/xr30-nand.dtb" "$NAND_DTBO" "$TMP_DIR/xr30.dtbo"
cp "$TMP_DIR/xr30-nand.dtb" "$BASE_DTB"
echo "Injected XR30 DTB into $BASE_DTB"

# 2. 精确锚定 cmcc_rax3000m，注入 SUPPORTED_DEVICES 避免 sysupgrade 校验拦截
MK_FILE="target/linux/mediatek/image/filogic.mk"
[ -f "$MK_FILE" ] \vert{}\vert{} { echo "Error: $MK_FILE not found"; exit 1; }
if ! grep -q 'cmcc,xr30-nand' "$MK_FILE"; then
    grep -qx 'define Device/cmcc_rax3000m' "$MK_FILE" || {
        echo "Error: define Device/cmcc_rax3000m not found in $MK_FILE"
        exit 1
    }
    sed -i '/^define Device\/cmcc_rax3000m$/a \  SUPPORTED_DEVICES += cmcc,xr30 cmcc,xr30-nand' "$MK_FILE"
    echo "Hooked SUPPORTED_DEVICES in $MK_FILE"
fi

# 3. 从 ImageBuilder 本地同源 base-files 提取 02_network / platform.sh 并注入 XR30 匹配项
#    上游 target/imagebuilder/files/Makefile 固定定义 APK_KEYS:=$(TOPDIR)/keys 与 --repositories-file $(TOPDIR)/repositories
APK_BIN="staging_dir/host/bin/apk"
[ -x "$APK_BIN" ] || { echo "Error: host apk binary not found at $APK_BIN"; exit 1; }

BASE_FILES_APK="$(find packages staging_dir/packages -name 'base-files-*.apk' 2>/dev/null | head -n 1 || true)"
if [ -z "$BASE_FILES_APK" ]; then
    "$APK_BIN" --repositories-file repositories --keys-dir keys fetch -o "$TMP_DIR" base-files
    BASE_FILES_APK="$(find "$TMP_DIR" -maxdepth 1 -name 'base-files-*.apk' | head -n 1)"
fi
: "${BASE_FILES_APK:?base-files-*.apk not found}"

mkdir -p "$TMP_DIR/base-files"
"$APK_BIN" extract --allow-untrusted --destination "$TMP_DIR/base-files" "$BASE_FILES_APK"

mkdir -p "$REPO_DIR/files/etc/board.d" "$REPO_DIR/files/lib/upgrade"
for rel in etc/board.d/02_network lib/upgrade/platform.sh; do
    awk '{print} /cmcc,rax3000m\|\\/{print "\tcmcc,xr30*|\\"}' "$TMP_DIR/base-files/$rel" > "$REPO_DIR/files/$rel"
    chmod +x "$REPO_DIR/files/$rel"
done

XR30_HOOKS="$(grep -c 'cmcc,xr30' "$REPO_DIR/files/etc/board.d/02_network" "$REPO_DIR/files/lib/upgrade/platform.sh" | awk -F: '{s+=$2} END{print s}')"
if [ "$XR30_HOOKS" -ne 4 ]; then
    echo "Error: expected 4 XR30 hooks (1x 02_network, 3x platform.sh), got $XR30_HOOKS"
    exit 1
fi
echo "Injected $XR30_HOOKS XR30 hooks from $(basename "$BASE_FILES_APK")"

# 4. 注册仓库固定的 Nikki 公钥与自定义源到 ImageBuilder（单一事实源，由 apk 原生验签解析）
mkdir -p keys
cp "$REPO_DIR/files/etc/apk/keys/nikki.pem" keys/nikki.pem
while IFS= read -r feed; do
    [ -n "$feed" ] || continue
    grep -qxF "$feed" repositories \vert{}\vert{} echo "$feed" >> repositories
done < "$REPO_DIR/files/etc/apk/repositories.d/customfeeds.list"