#!/bin/bash
# fetch_www.sh — 把游戏 www 资源从官方 APK 解压注入到 ios/www/（构建时执行，不进 git）
#
# 来源 APK（官方原包，与官网公布哈希一致）：
#   路径（本地）: ../apk/PokeExpedition-3.1.0.apk
#   下载地址（云端构建时用）: https://poke-ex.lozumi.com/files/PokeExpedition-3.1.0.apk
#   大小: 304,133,915 字节
#   SHA-256: d7d2e8318a8b3860ae6ee674571a3e00ee28d9d7ab60033f2f9ddb1956df070d
#
# 资源是游戏开发者（秘制のJN / Lozumi）的版权物，仅供 Joe 个人自签自用，
# 禁止把 www/ 推到任何公开仓库（.gitignore 已排除）。
#
# 用法: bash fetch_www.sh [APK路径]   缺省用 ../apk/PokeExpedition-3.1.0.apk
# 云端构建时先把 APK 下载到该缺省路径再执行本脚本即可。

set -euo pipefail
cd "$(dirname "$0")"

APK="${1:-../apk/PokeExpedition-3.1.0.apk}"
EXPECTED_SHA="d7d2e8318a8b3860ae6ee674571a3e00ee28d9d7ab60033f2f9ddb1956df070d"
EXPECTED_SIZE=304133915
EXPECTED_FILES=18250
EXPECTED_BYTES=341113134

if [ ! -f "$APK" ]; then
  echo "找不到 APK: $APK" >&2
  echo "请从 https://poke-ex.lozumi.com/files/PokeExpedition-3.1.0.apk 下载后放到 ../apk/" >&2
  exit 1
fi

SIZE=$(stat -c%s "$APK" 2>/dev/null || stat -f%z "$APK")
if [ "$SIZE" != "$EXPECTED_SIZE" ]; then
  echo "APK 大小不对: $SIZE != $EXPECTED_SIZE" >&2; exit 1
fi

SHA=$(shasum -a 256 "$APK" | awk '{print $1}')
if [ "$SHA" != "$EXPECTED_SHA" ]; then
  echo "APK SHA-256 不对: $SHA" >&2; exit 1
fi
echo "APK 校验通过: $SHA"

rm -rf www
mkdir -p www
# APK 本质是 zip，assets/www/ 前缀剥掉后即为站点根目录
unzip -q "$APK" 'assets/www/*' -d .tmp_www
mv .tmp_www/assets/www/* www/
rm -rf .tmp_www

COUNT=$(find www -type f | wc -l | tr -d ' ')
BYTES=$(find www -type f -print0 | xargs -0 wc -c | awk '$2=="total"{s+=$1} END {print s}')
echo "www 文件数: ${COUNT}（期望 ${EXPECTED_FILES}），总字节: ${BYTES}（期望 ${EXPECTED_BYTES}）"
if [ "$COUNT" != "$EXPECTED_FILES" ] || [ "$BYTES" != "$EXPECTED_BYTES" ]; then
  echo "警告: www 计数与 APK_INSPECTION.md 记录不一致，请核查" >&2
  exit 1
fi
echo "www 注入完成 -> $(pwd)/www"
