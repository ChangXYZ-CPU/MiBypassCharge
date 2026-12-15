SKIPUNZIP=0

# 安装横幅：不用方框包裹中文（中英文字符在 KSU 终端宽度不等，会错位）
ui_print " "
ui_print "  ======== MiBypassCharge ========"
ui_print "   smart_chg 官方停充位"
ui_print " "
# 版本号从 module.prop 动态读取，避免硬编码后忘记更新
if [ -f "$MODPATH/module.prop" ]; then
  _v=$(grep '^version=' "$MODPATH/module.prop" | head -1 | cut -d= -f2)
  [ -n "$_v" ] && ui_print "   $_v"
fi
ui_print " "
ui_print "  本模块附带一个壳 App（WebUI 界面 + 控制中心磁贴都依赖它）"
ui_print "  不装则无独立 App，旁路本身不受影响"
ui_print "  2.0.0-beta：后台守护/监听/通知暂已停用，仅保留手动开关"
ui_print " "

# 询问是否安装壳 App：音量上=确认安装，音量下=取消（不装）
# KSU installer 环境里用 getevent 读按键；读不到就默认安装（不阻塞刷入）
INSTALL_APP=1
GE=$(command -v getevent 2>/dev/null)
if [ -n "$GE" ] && [ -d /dev/input ]; then
  ui_print "  [音量上] 安装 App   [音量下] 不装"
  # 15 秒内等一次按键；EV_KEY(0x01) 音量上=KEY_VOLUMEUP(0x70) 下=KEY_VOLUMEDOWN(0x71)
  # getevent 无内置超时，用 timeout 包一层；监听所有 event 设备（音量键可能在任意一个上）
  _key=$(timeout 15 $GE -ql 2>/dev/null | grep -m1 -E 'KEY_VOLUME(UP|DOWN).*value=1' | head -1)
  case "$_key" in
    *VOLUMEDOWN*) INSTALL_APP=0; ui_print "  已选择：不安装 App" ;;
    *)            INSTALL_APP=1; ui_print "  已选择：安装 App" ;;
  esac
else
  ui_print "  无法读取按键，默认安装 App"
fi
# 写入标记供 service.sh 读取：0=跳过自动安装
_DATA=/data/adb/MiBypassCharge
mkdir -p "$_DATA" 2>/dev/null
[ "$INSTALL_APP" = "0" ] && echo 0 > "$_DATA/.skip_app" 2>/dev/null || rm -f "$_DATA/.skip_app" 2>/dev/null

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm_recursive "$MODPATH/bin" 0 0 0755 0755

set_perm "$MODPATH/service.sh"   0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/customize.sh" 0 0 0755

ui_print "- 安装完成（重启后生效）"
ui_print "- 打开方式：KernelSU → 模块 → MiBypassCharge → 打开"
ui_print "- 停充阈值等参数见 WebUI；配置不随升级丢失"
ui_print " "
