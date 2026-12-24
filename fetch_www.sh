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

# ---- 离线版（build 4 起）：把官方 bundle 191 增量包预先打进 www ----
# 开机即 bundle 191（资源与官方当前版一致），不必联网检查更新。
# 清单与增量包均取自官网，SHA-256 与官方频道公布值钉死校验。
PATCH191_MANIFEST_URL="https://poke-ex.lozumi.com/api/v1/bundles/191.json"
PATCH191_MANIFEST_SHA="8ca424df43a2e239849521ffcc98ac39f0f7f2662e361ccd8ce01e87bfbd3ef5"
PATCH191_PACK_URL="https://poke-ex.lozumi.com/packs/191/from-188.zip"
PATCH191_PACK_SHA="e43283a147ad59f0a4cd28496dfb7eb9f503edea51589ef57ab3f68d63c81b0f"
PATCH191_FILES=18250
PATCH191_BYTES=341178994

curl -fsSL -o .patch191.json "$PATCH191_MANIFEST_URL"
curl -fsSL -o .patch191.zip "$PATCH191_PACK_URL"
M_SHA=$(shasum -a 256 .patch191.json | awk '{print $1}')
P_SHA=$(shasum -a 256 .patch191.zip | awk '{print $1}')
if [ "$M_SHA" != "$PATCH191_MANIFEST_SHA" ] || [ "$P_SHA" != "$PATCH191_PACK_SHA" ]; then
  echo "bundle 191 补丁哈希不对: manifest=$M_SHA pack=$P_SHA" >&2; exit 1
fi
echo "bundle 191 补丁校验通过"

python3 - <<'PYEOF'
import json, zipfile, hashlib, os, sys
old = json.load(open('www/bundle-manifest.json'))
new = json.load(open('.patch191.json'))
assert new['bundle'] == 191, new['bundle']
z = zipfile.ZipFile('.patch191.zip')
changed = 0
for path, (sha, size) in new['files'].items():
    if old['files'].get(path) == [sha, size]:
        continue
    ext = '.' + path.rsplit('.', 1)[-1]
    data = z.read(sha + ext)
    assert hashlib.sha256(data).hexdigest() == sha and len(data) == size, path
    dest = os.path.join('www', path)
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    with open(dest, 'wb') as f:
        f.write(data)
    changed += 1
assert changed == 13, changed
builtin = {k: new[k] for k in ('assets', 'bundle', 'files', 'format', 'nativeApi', 'version')}
with open('www/bundle-manifest.json', 'w') as f:
    json.dump(builtin, f, separators=(',', ':'))
print('bundle 191 补丁已应用: 替换文件', changed)
PYEOF
rm -f .patch191.json .patch191.zip

COUNT=$(find www -type f | wc -l | tr -d ' ')
BYTES=$(find www -type f -print0 | xargs -0 wc -c | awk '$2=="total"{s+=$1} END {print s}')
echo "打补丁后 www 文件数: ${COUNT}（期望 ${PATCH191_FILES}），总字节: ${BYTES}（期望 ${PATCH191_BYTES}）"
if [ "$COUNT" != "$PATCH191_FILES" ] || [ "$BYTES" != "$PATCH191_BYTES" ]; then
  echo "警告: 打补丁后 www 计数不一致，请核查" >&2
  exit 1
fi
echo "www 注入完成（bundle 191） -> $(pwd)/www"
