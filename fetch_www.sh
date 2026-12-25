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

# ---- 基底 bundle（build 4 起预打增量包；build 10 起升到 196）：把官方 bundle 196 增量包预先打进 www ----
# 开机即 bundle 196（资源与官方当前版一致），不必联网检查更新。
# APK 内置基底是 188，用 from-188 一步包直达 196（14 个文件）。
# 清单与增量包均取自官网，SHA-256 与官方频道公布值钉死校验。
PATCH196_MANIFEST_URL="https://poke-ex.lozumi.com/api/v1/bundles/196.json"
PATCH196_MANIFEST_SHA="c7beaa610b353cc2d12c6c44cf92f9c948c4d462e7a0aaf237282647c30e6334"
PATCH196_PACK_URL="https://poke-ex.lozumi.com/packs/196/from-188.zip"
PATCH196_PACK_SHA="596bc9dcec0fbe0f6e42422fd0bcd5bae392175afd2065062f5ce35d97758968"
PATCH196_FILES=18250
PATCH196_BYTES=341341641

curl -fsSL -o .patch196.json "$PATCH196_MANIFEST_URL"
curl -fsSL -o .patch196.zip "$PATCH196_PACK_URL"
M_SHA=$(shasum -a 256 .patch196.json | awk '{print $1}')
P_SHA=$(shasum -a 256 .patch196.zip | awk '{print $1}')
if [ "$M_SHA" != "$PATCH196_MANIFEST_SHA" ] || [ "$P_SHA" != "$PATCH196_PACK_SHA" ]; then
  echo "bundle 196 补丁哈希不对: manifest=$M_SHA pack=$P_SHA" >&2; exit 1
fi
echo "bundle 196 补丁校验通过"

python3 - <<'PYEOF'
import json, zipfile, hashlib, os, sys
old = json.load(open('www/bundle-manifest.json'))
new = json.load(open('.patch196.json'))
assert new['bundle'] == 196, new['bundle']
z = zipfile.ZipFile('.patch196.zip')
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
assert changed == 14, changed
builtin = {k: new[k] for k in ('assets', 'bundle', 'files', 'format', 'nativeApi', 'version')}
with open('www/bundle-manifest.json', 'w') as f:
    json.dump(builtin, f, separators=(',', ':'))
print('bundle 196 补丁已应用: 替换文件', changed)
PYEOF
rm -f .patch196.json .patch196.zip

COUNT=$(find www -type f | wc -l | tr -d ' ')
BYTES=$(find www -type f -print0 | xargs -0 wc -c | awk '$2=="total"{s+=$1} END {print s}')
echo "打补丁后 www 文件数: ${COUNT}（期望 ${PATCH196_FILES}），总字节: ${BYTES}（期望 ${PATCH196_BYTES}）"
if [ "$COUNT" != "$PATCH196_FILES" ] || [ "$BYTES" != "$PATCH196_BYTES" ]; then
  echo "警告: 打补丁后 www 计数不一致，请核查" >&2
  exit 1
fi

# ---- 私服版（build 8 起；build 10 基底升 196——account.js 与 191 逐字节相同、start.js 锚点未变，7 处补丁原样沿用）：对 _expedition/game.js 打私服补丁（与安卓 prepare_www.sh 同一套） ----
# 前四处是私服指向；后三处是 build 9 的家里简化版表单补丁（登录/注册去邮箱、验证码、勾选）。
# 原生层 ApiClient（host 写死拼接）/ WSClient（validateURL 改写）已把账号与对战流量
# 钉死家里私服，这一层是纵深防御：让 JS 自己拼的 SITE / siteBase / REMOTE_WS 也只
# 指向私服。热更新（按 Joe 指令仍走官方）覆盖 www 后补丁会失效，但桥层改写兜底，
# 账号/对战流量仍只落私服。逐处断言命中次数，命中不符即中止构建。
python3 - <<'PYEOF'
path = 'www/_expedition/game.js'
src = open(path, encoding='utf-8').read()
patches = [
    ('SITE = "https://poke-ex.lozumi.com"',
     'SITE = "https://poke.joegino.top"'),
    (r'/^https:\/\/poke-ex\.lozumi\.com(\/[a-z0-9-]+)?\/?$/',
     r'/^https:\/\/poke\.joegino\.top\/?$/'),
    ('REMOTE_WS = "wss://poke-ex.lozumi.com/api/battle/v1/ws"',
     'REMOTE_WS = "wss://poke.joegino.top/api/battle/v1/ws"'),
    # wsUrl() 与节点探测 probeOne 两处用 siteBase().replace(/^https:/, "wss:") 拼 wss 地址，
    # siteBase 已是 https://poke.joegino.top，官方原样保留即得到 wss://poke.joegino.top/...（无端口）。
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
    assert n == want, f'私服补丁命中 {n} 次（期望 {want}）: {old[:60]}'
    src = src.replace(old, new)
open(path, 'w', encoding='utf-8').write(src)
print('私服补丁已应用: 6 处')
PYEOF

# ---- 补丁 8（build 10 起）：水印图只保留「宝可梦·远征」 ----
# 开始画面左下角水印 _expedition/assets/ui/watermark.png（原图 158×14）左半是标题
# 「宝可梦·远征」、右半是「B站@秘制のJN」署名，Joe 指定删去署名。新图由原图裁去右半
# 得到（73×14，左半逐像素不变），以 base64 文本存放在 assets/watermark-title-only.png.b64
# （仓库只推文本文件，构建时解码还原；图源就是官方原图本身，不含任何外部素材）。
# 同步把 bundle-manifest.json 里该文件的登记改成新图的哈希/大小，保持清单与文件一致：
# 客户端 attest 按文件实际字节算哈希、私服不验 digest，改图不影响进服；热更新差量
# 比对以清单为准据，官方将来若换这张图会照常覆盖回来（与前 7 处补丁同命）。
python3 - <<'PYEOF'
import base64, hashlib, json
WM_SHA = 'ebc352174d82cd8c24c2ff3ed81f2ce2791ac50ef99af11c0c59270f9dcc7202'
data = base64.b64decode(open('assets/watermark-title-only.png.b64').read())
assert hashlib.sha256(data).hexdigest() == WM_SHA, '水印图资产哈希不对'
dest = 'www/_expedition/assets/ui/watermark.png'
with open(dest, 'wb') as f:
    f.write(data)
assert hashlib.sha256(open(dest, 'rb').read()).hexdigest() == WM_SHA, '水印图替换后哈希不对'
mpath = 'www/bundle-manifest.json'
m = json.load(open(mpath))
m['files']['_expedition/assets/ui/watermark.png'] = [WM_SHA, len(data)]
with open(mpath, 'w') as f:
    json.dump(m, f, separators=(',', ':'))
print('水印补丁已应用: 第 8 处（watermark.png 只保留「宝可梦·远征」）')
PYEOF
echo "www 注入完成（bundle 196 + 补丁共 7 处） -> $(pwd)/www"
