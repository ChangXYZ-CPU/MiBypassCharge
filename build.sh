#!/usr/bin/env bash
# 打包模块：读 module/module.prop 的 version，生成 MiBypassCharge-<版本>.zip
set -e
cd "$(dirname "$0")"

VER=$(awk -F= '/^version=/{print $2}' module/module.prop | tr -d '\r')
[ -n "$VER" ] || { echo "读不到版本号"; exit 1; }
mkdir -p release
OUT="release/MiBypassCharge-${VER}.zip"
[ -f "$OUT" ] && rm -f "$OUT"

python - "$OUT" "$VER" <<'PY'
import os, sys, zipfile, hashlib
out = sys.argv[1]
ver = sys.argv[2]
base = os.path.dirname(os.path.abspath(__file__))
root = os.path.join(base, 'module')
# 内置壳 App：默认取本地构建产物；可用 APK 环境变量覆盖
apk = os.environ.get('APK') or os.path.join(
    os.path.dirname(base), 'MiBypassCharge-shell', 'app', 'build', 'outputs',
    'apk', 'debug', 'app-debug.apk')
if not os.path.isfile(apk):
    print('!! 找不到壳 App APK:', apk); sys.exit(1)
README = """MiBypassCharge — 旁路供电 (K70)
版本: %s

插电后充到设定电量就停充，手机改由适配器直供（电池 0W）；
低于阈值后由充电驱动自行补电。停充走小米官方 smart_chg 位，
与安全中心「导航断充保护」同款，驱动自保持，拔插不丢。

2.1.0：新增开机自愈（重启后自动修复 smart_chg 被清零）、
快充提示电量设置（长按顶部状态胶囊）与一次性去闪（点按状态胶囊）；
后台守护/监听/通知保持移除；「本次充满」为临时操作（拔电后恢复阈值）。
KernelSU 模块：脚本 + WebUI，并内置一个壳 App（用于打开 WebUI 与磁贴，首次开机自动安装）。
适配 Redmi K70（vermeer / HyperOS 2 / Android 15）；其他机型未测试。

开源地址: https://github.com/ChangXYZ-CPU/MiBypassCharge
使用说明 / 更新日志 / 免责声明见仓库 README.md 与 DISCLAIMER.md。

修改系统充电行为有风险，请自行承担。安装前请备份数据。
""" % ver
with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as z:
    for dp, dn, fns in os.walk(root):
        for fn in fns:
            p = os.path.join(dp, fn)
            z.write(p, os.path.relpath(p, root).replace('\\', '/'))
    z.write(apk, 'apk/MiBypassCharge.apk')
    print('内置 App:', os.path.relpath(apk, base), os.path.getsize(apk), 'bytes')
    z.writestr('README.txt', README.encode('utf-8'))
with zipfile.ZipFile(out) as z:
    bad = [n for n in z.namelist() if n.endswith(('.sh', '.prop', '.html', '.css')) and b'\r\n' in z.read(n)]
    print('文件数:', len(z.namelist()))
    if bad:
        print('!! 含 CRLF，mksh 会报错:', bad); sys.exit(1)
d = open(out, 'rb').read()
print('输出:', out, len(d), 'bytes')
print('MD5 :', hashlib.md5(d).hexdigest())
PY
