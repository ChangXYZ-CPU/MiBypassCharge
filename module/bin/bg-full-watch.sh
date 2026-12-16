#!/system/bin/sh
# bg-full-watch.sh — 本次充满期间的拔电监听（事件驱动）
#
# 由 bg-ctl full 拉起：监听 battery_status 事件的 plugged 字段；
# 听到拔电（plugged=0）→ 恢复 MODE=auto、把 THRESHOLD_ON 写回 smart_chg、bp_on=1，
# 然后退出。无周期巡检、无看门狗（2.0.0-beta 设计取舍：漏事件时留着 full，重启复位）。
# 不调用 wake_app/wake_daemon，不影响通知与旧守护链。

MODDIR=${MODDIR:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}
DATA_DIR=${DATA_DIR_OVERRIDE:-/data/adb/MiBypassCharge}
export MODDIR DATA_DIR_OVERRIDE="$DATA_DIR"

# 公共函数：配置、smart_chg、日志
. "$MODDIR/bin/bg-lib.sh"

LOCK=$DATA_DIR/.fullwatch.lock
OUT=$DATA_DIR/.fullwatch.out
LC=""

# 单实例（mkdir 原子）。陈旧锁：主进程已死就清理，并顺手杀掉遗留的 logcat 子进程。
if ! mkdir "$LOCK" 2>/dev/null; then
  old=$(cat "$LOCK/pid" 2>/dev/null)
  if [ -n "$old" ] && [ -r "/proc/$old/cmdline" ]; then
    case "$(cat "/proc/$old/cmdline" 2>/dev/null)" in
      *bg-full-watch.sh*) exit 0 ;;
    esac
  fi
  oldlc=$(cat "$LOCK/lcpid" 2>/dev/null)
  case "$oldlc" in ''|*[!0-9]*) : ;; *) kill "$oldlc" 2>/dev/null ;; esac
  rm -rf "$LOCK" 2>/dev/null
  mkdir "$LOCK" 2>/dev/null || exit 0
fi
echo $$ > "$LOCK/pid" 2>/dev/null

# 脱离 KSU 管理器的 app 进程组
cg_escape

cleanup() {
  [ -n "$LC" ] && kill "$LC" 2>/dev/null
  rm -f "$OUT" 2>/dev/null
  [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$$" ] && rm -rf "$LOCK" 2>/dev/null
}
trap cleanup EXIT

restore_auto() {
  load_conf
  if [ "$ENABLED" != "1" ]; then
    logi "full-watch: disabled before unplug, exit"
    return 0
  fi
  if [ "$MODE" != "full" ]; then
    logi "full-watch: mode=$MODE not full, exit"
    return 0
  fi
  set_key MODE auto
  load_conf
  if smart_set "$THRESHOLD_ON"; then
    write_bp 1
    logi "full-watch: unplug -> auto th=$THRESHOLD_ON"
  else
    logi "full-watch: unplug but smart_set failed"
  fi
}

load_conf
find_bat
batt_info

# 拉起前就已经拔电了（点击瞬间拔掉的竞态）：直接恢复
if [ "$ENABLED" != "1" ] || [ "$MODE" != "full" ]; then
  exit 0
fi
if ! on_charger; then
  restore_auto
  exit 0
fi

while true; do
  # 每次（重）起 logcat 前确认会话还在（取消/关总开关/重启后不误写）
  load_conf
  if [ "$ENABLED" != "1" ] || [ "$MODE" != "full" ]; then
    exit 0
  fi
  TS=$(date '+%m-%d %H:%M:%S.000')
  : > "$OUT" 2>/dev/null
  logcat -b events -s battery_status:I -T "$TS" -m 1 > "$OUT" 2>/dev/null &
  LC=$!
  echo "$LC" > "$LOCK/lcpid" 2>/dev/null
  wait "$LC"
  LC=""
  line=$(cat "$OUT" 2>/dev/null)
  case "$line" in
    *battery_status:*) ;;
    *)
      # logcat 退出/buffer 重置/无输出：稍等重来（不是周期巡检）
      sleep 2
      continue
      ;;
  esac
  # battery_status: [status, health, present, plugged, technology]
  rest=${line#*battery_status:}
  rest=${rest#*[}
  rest=${rest#*,}          # 去掉 status
  rest=${rest#*,}          # 去掉 health
  rest=${rest#*,}          # 去掉 present
  pl=${rest%%,*}           # plugged
  case "$pl" in
    ''|*[!0-9]*) continue ;;
  esac
  if [ "$pl" = "0" ]; then
    restore_auto
    exit 0
  fi
done
