#!/bin/bash
# prepare_www.sh — 为安卓私服版准备 www 资源（构建时执行，产物不进 git）
#
# 流程（与 ios/fetch_www.sh 同源同校验）：
#   1) 官方 3.1.0 APK 验大小 + SHA-256（钉死值），解出 assets/www（bundle 188）
#   2) 打官方 bundle 191 增量包（清单/增量包哈希钉死校验），与 iOS 版内置资源一致
#   3) 对 _expedition/game.js 打「私服补丁」（逐处断言命中次数）：前四处是私服指向，
#      后三处是家里简化版表单补丁（Joe 2026-12-25：登录/注册去邮箱、验证码、勾选）：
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

# ---- 私服补丁 + 家里简化版表单补丁（逐处断言命中次数） ----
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
    # 家里简化版表单（Joe 2026-12-25）：登录只输账户名+密码——把 loginView 的
    # 验证码框换成空占位 + 固定假值（服务端已不验验证码，假值只是过客户端非空检查），
    # 标题「用户名或邮箱」改回「用户名」（私服登录只认用户名）。
    (('    const [fu, u] = field("用户名或邮箱", { type: "text", maxlength: "254", autocomplete: "username", value: prefGet("lastUser") || "" }), [fp, p] = field("密码", { type: "password", maxlength: "128", autocomplete: "current-password" });' + chr(10) + '    const cap = captchaBox(), msg = msgEl();'),
     ('    const [fu, u] = field("用户名", { type: "text", maxlength: "254", autocomplete: "username", value: prefGet("lastUser") || "" }), [fp, p] = field("密码", { type: "password", maxlength: "128", autocomplete: "current-password" });' + chr(10) + '    const cap = { el: h3("span", {}), value: () => ({ captchaId: "", captcha: "home" }), refresh: () => {} }, msg = msgEl();')),
    # 注册不要邮箱：registerView 的邮箱字段换成空占位（提交时 email 传空串，服务端不要求）
    ('    const [fe, e] = field("邮箱", { type: "email", maxlength: "254", autocomplete: "email", placeholder: "找回密码用；一个邮箱只能注册一个账号" });',
     '    const fe = h3("span", {}), e = { value: "" };'),
    # 注册不要验证码、不用勾选：验证码框换空占位+假值；年龄/协议两个勾选框换成
    # 预置 checked=true 的空占位，提交路径上的两道勾选检查直接通过
    ('    const cap = captchaBox(), msg = msgEl(), age = h3("input", { type: "checkbox", class: "start-age" }), agree = h3("input", { type: "checkbox", class: "start-agree" });',
     '    const cap = { el: h3("span", {}), value: () => ({ captchaId: "", captcha: "home" }), refresh: () => {} }, msg = msgEl(), age = Object.assign(h3("span", {}), { checked: true }), agree = Object.assign(h3("span", {}), { checked: true });'),
]
for old, new, *expect in patches:
    want = expect[0] if expect else 1
    n = src.count(old)
    assert n == want, f'补丁命中 {n} 次（期望 {want}）: {old[:60]}'
    src = src.replace(old, new)
open(path, 'w', encoding='utf-8').write(src)
print('私服补丁已应用: 7 处')
PYEOF

echo "www 准备完成（bundle 191 + 私服补丁） -> $(pwd)/$WWW"
