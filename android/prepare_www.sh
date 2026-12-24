#!/bin/bash
# prepare_www.sh — 为安卓私服版准备 www 资源（构建时执行，产物不进 git）
#
# 流程（与 ios/fetch_www.sh 同源同校验）：
#   1) 官方 3.1.0 APK 验大小 + SHA-256（钉死值），解出 assets/www（bundle 188）
#   2) 打官方 bundle 191 增量包（清单/增量包哈希钉死校验），与 iOS 版内置资源一致
#   3) 对 _expedition/game.js 打四处「私服补丁」（每处断言恰好命中 1 次）：
#      - SITE 常量            -> http://192.168.3.123:8000
#      - siteBase() 正则      -> 只认 http://192.168.3.123:8000
#      - REMOTE_WS 常量       -> ws://192.168.3.123:8000/api/battle/v1/ws
#      - wsUrl() 的 https:->wss: 替换改为 http:->ws:（私服是明文 http/ws）
#      说明：账号/云存档/进服链流量实际走原生桥（ApiClient 钉死私服），
#      对战 WS 由 WsClient 白名单+改写兜底；这四处补丁让 www 层的
#      siteBase/wsUrl 也只指向私服。热更新通道按 Joe 指令仍走官方（资源包
#      公开下载），若官方新 bundle 覆盖 game.js，补丁会失效——但桥层钉死
#      与 WS 改写保证账号与对战流量永远只落私服（版本漂移观察项）。
#
# 用法: bash prepare_www.sh [APK路径]
#   缺省依次找 ../apk310/PokeExpedition-3.1.0.apk、../apk/PokeExpedition-3.1.0.apk

set -euo pipefail
cd "$(dirname "$0")"

APK="${1:-}"
if [ -z "$APK" ]; then
  for cand in ../apk310/PokeExpedition-3.1.0.apk ../apk/PokeExpedition-3.1.0.apk; do
    if [ -f "$cand" ]; then APK="$cand"; break; fi
  done
fi
EXPECTED_SHA="d7d2e8318a8b3860ae6ee674571a3e00ee28d9d7ab60033f2f9ddb1956df070d"
EXPECTED_SIZE=304133915

if [ -z "$APK" ] || [ ! -f "$APK" ]; then
  echo "找不到官方 3.1.0 APK，请从 https://poke-ex.lozumi.com/files/PokeExpedition-3.1.0.apk 下载后作为参数传入" >&2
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

WORK=.www_work
rm -rf "$WORK" app/src/main/assets/www
mkdir -p "$WORK" app/src/main/assets/www
unzip -q "$APK" 'assets/www/*' -d "$WORK"
mv "$WORK"/assets/www/* app/src/main/assets/www/
rm -rf "$WORK"
WWW=app/src/main/assets/www

# ---- bundle 191 增量包（与 ios/fetch_www.sh 同一组钉死值） ----
PATCH191_MANIFEST_URL="https://poke-ex.lozumi.com/api/v1/bundles/191.json"
PATCH191_MANIFEST_SHA="8ca424df43a2e239849521ffcc98ac39f0f7f2662e361ccd8ce01e87bfbd3ef5"
PATCH191_PACK_URL="https://poke-ex.lozumi.com/packs/191/from-188.zip"
PATCH191_PACK_SHA="e43283a147ad59f0a4cd28496dfb7eb9f503edea51589ef57ab3f68d63c81b0f"

curl -fsSL -o .patch191.json "$PATCH191_MANIFEST_URL"
curl -fsSL -o .patch191.zip "$PATCH191_PACK_URL"
M_SHA=$(shasum -a 256 .patch191.json | awk '{print $1}')
P_SHA=$(shasum -a 256 .patch191.zip | awk '{print $1}')
if [ "$M_SHA" != "$PATCH191_MANIFEST_SHA" ] || [ "$P_SHA" != "$PATCH191_PACK_SHA" ]; then
  echo "bundle 191 补丁哈希不对: manifest=$M_SHA pack=$P_SHA" >&2; exit 1
fi
echo "bundle 191 补丁校验通过"

WWW="$WWW" python3 - <<'PYEOF'
import json, zipfile, hashlib, os
www = os.environ['WWW']
old = json.load(open(os.path.join(www, 'bundle-manifest.json')))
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
    dest = os.path.join(www, path)
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    with open(dest, 'wb') as f:
        f.write(data)
    changed += 1
assert changed == 13, changed
builtin = {k: new[k] for k in ('assets', 'bundle', 'files', 'format', 'nativeApi', 'version')}
with open(os.path.join(www, 'bundle-manifest.json'), 'w') as f:
    json.dump(builtin, f, separators=(',', ':'))
print('bundle 191 补丁已应用: 替换文件', changed)
PYEOF
rm -f .patch191.json .patch191.zip

COUNT=$(find "$WWW" -type f | wc -l | tr -d ' ')
if [ "$COUNT" != "18250" ]; then
  echo "www 文件数不对: $COUNT != 18250" >&2; exit 1
fi
echo "www 文件数: $COUNT"

# ---- 四处私服补丁（逐处断言命中次数） ----
WWW="$WWW" python3 - <<'PYEOF'
import os
path = os.path.join(os.environ['WWW'], '_expedition', 'game.js')
src = open(path, encoding='utf-8').read()
patches = [
    ('SITE = "https://poke-ex.lozumi.com"',
     'SITE = "http://192.168.3.123:8000"'),
    (r'/^https:\/\/poke-ex\.lozumi\.com(\/[a-z0-9-]+)?\/?$/',
     r'/^http:\/\/192\.168\.3\.123:8000\/?$/'),
    ('REMOTE_WS = "wss://poke-ex.lozumi.com/api/battle/v1/ws"',
     'REMOTE_WS = "ws://192.168.3.123:8000/api/battle/v1/ws"'),
    # wsUrl() 与节点探测 probeOne 两处拼 WS 地址，命中 2 次都改
    ('.replace(/^https:/, "wss:")',
     '.replace(/^http:/, "ws:")', 2),
]
for old, new, *expect in patches:
    want = expect[0] if expect else 1
    n = src.count(old)
    assert n == want, f'补丁命中 {n} 次（期望 {want}）: {old[:60]}'
    src = src.replace(old, new)
open(path, 'w', encoding='utf-8').write(src)
print('私服补丁已应用: 4 处')
PYEOF

echo "www 准备完成（bundle 191 + 私服补丁） -> $(pwd)/$WWW"
