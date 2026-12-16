#!/system/bin/sh
# service.sh — 开机一次性应用限值（2.0.0-beta）
#
# v2.0.0-beta：不再拉起 bg-supervise / bg-daemon / bg-watch。
# 这里只装壳 App、清理旧版残留进程，然后让 bg-ctl boot 把阈值写进 smart_chg 一次，
# 之后由驱动自己到点停充、按自带窄迟滞补电。

MODDIR=${0%/*}
DATA=/data/adb/MiBypassCharge

mkdir -p "$DATA" 2>/dev/null

# 等待系统启动完成
i=0
while [ "$(getprop sys.boot_completed)" != "1" ]; do
  sleep 2
  i=$((i + 1))
  [ "$i" -gt 90 ] && break
done

# 再多等一会儿，等充电驱动初始化完
sleep 8

# ---- 内置壳 App：版本变化时装上/更新，之后每次开机不再重复 ----
APP_PKG=io.github.mibypasscharge
APP_APK="$MODDIR/apk/MiBypassCharge.apk"
APP_VER=$(awk -F= '/^version=/{print $2}' "$MODDIR/module.prop" 2>/dev/null | tr -d '\r' | sed 's/^v//')

# customize.sh 里用户选了"不装 App"就跳过（标记存在即跳过）
if [ -f "$DATA/.skip_app" ]; then
  APP_APK=""
fi

if [ -f "$APP_APK" ] && [ -n "$APP_VER" ]; then
  _installed=$(cat "$DATA/.app_ver" 2>/dev/null)
  if [ "$_installed" != "$APP_VER" ]; then
    # 已装过就覆盖安装（保留数据）；签名变了会失败，再退回卸载重装
    if pm path "$APP_PKG" >/dev/null 2>&1; then
      pm install -r "$APP_APK" >/dev/null 2>&1 || {
        pm uninstall "$APP_PKG" >/dev/null 2>&1
        pm install "$APP_APK" >/dev/null 2>&1
      }
    else
      pm install "$APP_APK" >/dev/null 2>&1
    fi
    # 只有真的装上了才写标记，避免下次开机又装一遍
    if pm path "$APP_PKG" >/dev/null 2>&1; then
      echo "$APP_VER" > "$DATA/.app_ver"
      # 通知权限：首次安装后直接给，省得用户还要去设置里点
      pm grant "$APP_PKG" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1
    fi
  fi
fi

# 清掉上一次残留（重启后 pid 文件还在的情况）
if [ -f "$DATA/supervisor.pid" ]; then
  _o=$(cat "$DATA/supervisor.pid" 2>/dev/null)
  [ -n "$_o" ] && kill "$_o" 2>/dev/null
  sleep 1
fi
# 按脚本名匹配（pid 会被复用，只看 pid 不可靠）
pkill -f "bg-watch.sh" 2>/dev/null
pkill -f "bg-supervise.sh" 2>/dev/null
pkill -f "bg-daemon.sh" 2>/dev/null
pkill -f "bg-full-watch.sh" 2>/dev/null
sleep 1

# 开机清掉上次遗留的锁（pid 会被复用，留着只会误导）
rm -rf "$DATA/.watch.lock" 2>/dev/null
rm -rf "$DATA/.fullwatch.lock" "$DATA/.fullwatch.out" 2>/dev/null

# 统一交给 bg-ctl boot：ENABLED=0 时只恢复充电；ENABLED=1 时只写一次驱动节点。
# 2.0.0-beta 两种情况都不留常驻进程。
MODDIR="$MODDIR" sh "$MODDIR/bin/bg-ctl.sh" boot >/dev/null 2>&1
