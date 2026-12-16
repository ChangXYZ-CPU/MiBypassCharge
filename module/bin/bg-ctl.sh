#!/system/bin/sh
# bg-ctl.sh — 控制接口（WebUI 调用）
#
#   status            输出实时状态（直接读 sysfs，不是旧文件）
#   get               输出配置
#   set KEY VALUE     改配置
#   boot              开机一次性应用限值（service.sh 调；重启会把本次充满复位为 auto）
#   full              本次充满：插电时清掉停充位，拉起拔电事件 watch（MODE=full）
#   auto              恢复自动（按钮「恢复自动」/ 取消本次充满），按阈值裁决
#   stop              彻底停止（关总开关时用，零常驻省电）
#   pause             本次退出旁路：恢复充电，拔电后自动解除（下次插电照常）
#   resume            解除"本次退出"，回到自动裁决
#   log [n]           日志尾部
#   restart           按当前配置重新写一次驱动节点
#
# v2.0.0-beta：后台守护 / 通知全部停用，只保留一次性写驱动节点。
#   总开关开 = 写 smart_chg 阈值后交给驱动自行维持；关 = 两步复位恢复充电。
#   「本次充满」是临时单次事件：清掉停充位 + 一个 logcat 拔电 watch；拔电即恢复 auto。
#   不再拉起 bg-supervise / bg-daemon / bg-watch，也不再唤醒 App 发通知。
#
# v1.7.2：去掉独立的"手动充电"模式（force_off）。用户关掉旁路总开关就等价于
#        手动充电，没必要多一个模式；按钮改成"手动旁路 ↔ 恢复自动"两态。

MODDIR=${MODDIR:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}
. "$MODDIR/bin/bg-lib.sh"

# 第一件事：如果自己是 WebUI(ksu.exec) 拉起来的，先脱离管理器 app 进程组。
# 必须在本脚本 fork 任何后台进程（supervise / watch）之前做，子进程才会继承根组。
# 默认静默：status 被 WebUI 每 3 秒轮询一次，只有 bg-supervise 会写那行取证日志。
cg_escape

load_conf
find_bat
batt_info

ONCH=0
on_charger && ONCH=1

# 改完配置后按新配置校正一次停充位。
# v2.0.0-beta：没有守护轮询，驱动自己到点停、按自带窄迟滞补电；
# 这里只负责把阈值/当前电量一次性写进 smart_chg（拔电时也写，驱动保持到下次插电）。
reconcile() {
  if [ "$ENABLED" != "1" ]; then
    smart_clear; write_bp 0
  elif [ "$MODE" = "full" ]; then
    # 本次充满中：不要写阈值把停充位又立起来；等拔电 watch 恢复 auto
    write_bp 0
  else
    _lv=$THRESHOLD_ON
    [ -z "$_lv" ] && _lv=80
    [ "$_lv" -lt 20 ] 2>/dev/null && _lv=20
    [ "$_lv" -gt 100 ] 2>/dev/null && _lv=100
    if smart_set "$_lv"; then write_bp 1; else write_bp 0; fi
  fi
}

# ---- 进程管理：关总开关时彻底停掉，零常驻、零唤醒 ----
# 关键：supervise 会在 daemon 退出后 3 秒把它拉起来，所以必须先停 supervise，
# 再停 daemon 和 watch，否则杀了 daemon 又活过来，等于没停。
supervise_pids() {
  for p in $(pgrep -f "bg-supervise[.]sh" 2>/dev/null); do
    [ -r "/proc/$p/cmdline" ] || continue
    case "$(cat "/proc/$p/cmdline" 2>/dev/null)" in
      *bg-supervise.sh*) echo "$p" ;;
    esac
  done
}

daemon_pids() {
  for p in $(pgrep -f "bg-daemon[.]sh" 2>/dev/null); do
    [ -r "/proc/$p/cmdline" ] || continue
    case "$(cat "/proc/$p/cmdline" 2>/dev/null)" in
      *bg-daemon.sh*) echo "$p" ;;
    esac
  done
}

# 彻底停止：先 supervise（防止它拉起 daemon），再 daemon，再 watch
stop_all() {
  full_watch_stop
  for p in $(supervise_pids); do kill "$p" 2>/dev/null; done
  for p in $(daemon_pids); do kill "$p" 2>/dev/null; done
  watch_stop
  # 轮询等退出，没了就立刻走（省掉固定 sleep 1）
  i=0
  while [ "$i" -lt 10 ]; do
    [ -z "$(supervise_pids)" ] && [ -z "$(daemon_pids)" ] && break
    sleep 0.2
    i=$((i + 1))
  done
  # 兜底强杀（supervise 可能在 sleep 3 里，TERM 后仍会再拉一次）
  for p in $(supervise_pids); do kill -9 "$p" 2>/dev/null; done
  for p in $(daemon_pids); do kill -9 "$p" 2>/dev/null; done
  rm -f "$DATA_DIR/daemon.pid" "$DATA_DIR/supervisor.pid" 2>/dev/null
}

# 完整启动：开机 / 重新打开总开关时用
start_all() {
  # v2.0.0-beta：常驻链路已停用，不再拉起 supervise / daemon / watch。
  return 0
}

# 监听器开关：关掉省 ~0.23% 单核，代价是插拔要等巡检周期才被发现
watch_start() {
  # 去重要彻底：只要已经有任何活着的 watch 实例（含子 shell），就不再起。
  # 旧版只看锁文件里的单个 pid，锁被覆盖/残留时漏判，导致反复 boot 堆出 4 个实例。
  [ -n "$(watch_pids)" ] && return 0
  setsid sh "$MODDIR/bin/bg-watch.sh" >/dev/null 2>&1 < /dev/null &
}

# 找所有真正在跑的 bg-watch 进程（不能只信锁文件：pid 会复用、锁可能残留）
watch_pids() {
  for p in $(pgrep -f "bg-watch[.]sh" 2>/dev/null); do
    [ -r "/proc/$p/cmdline" ] || continue
    case "$(cat "/proc/$p/cmdline" 2>/dev/null)" in
      *bg-watch.sh*) echo "$p" ;;
    esac
  done
}

watch_stop() {
  # 先 TERM 所有实例（主+子 shell 都被 watch_pids 认 cmdline 抓到）
  for p in $(watch_pids); do kill "$p" 2>/dev/null; done
  # 轮询等待退出，没了就立刻返回（不再固定睡两轮，关闭响应从 ~3s 降到 ~0.2s）
  i=0
  while [ "$i" -lt 10 ]; do
    [ -z "$(watch_pids)" ] && break
    sleep 0.2
    i=$((i + 1))
  done
  # 还没死透就强杀一次
  for p in $(watch_pids); do kill -9 "$p" 2>/dev/null; done
  rm -rf "$DATA_DIR/.watch.lock" 2>/dev/null
}

watch_status() {
  [ -n "$(watch_pids)" ] && echo "1" || echo "0"
}

# ---- 「本次充满」的拔电 watch ----
# 找所有真正在跑的 bg-full-watch 进程（cmdline 校验，不能只信锁文件）
full_watch_pids() {
  for p in $(pgrep -f "bg-full-watch[.]sh" 2>/dev/null); do
    [ -r "/proc/$p/cmdline" ] || continue
    case "$(cat "/proc/$p/cmdline" 2>/dev/null)" in
      *bg-full-watch.sh*) echo "$p" ;;
    esac
  done
}

full_watch_stop() {
  # 先记下 logcat 子进程 pid（watcher 写在锁目录里），再杀 watcher 主进程
  _lc=$(cat "$DATA_DIR/.fullwatch.lock/lcpid" 2>/dev/null)
  for p in $(full_watch_pids); do kill "$p" 2>/dev/null; done
  case "$_lc" in ''|*[!0-9]*) : ;; *) kill "$_lc" 2>/dev/null ;; esac
  i=0
  while [ "$i" -lt 10 ]; do
    [ -z "$(full_watch_pids)" ] && break
    sleep 0.2
    i=$((i + 1))
  done
  for p in $(full_watch_pids); do kill -9 "$p" 2>/dev/null; done
  rm -rf "$DATA_DIR/.fullwatch.lock" "$DATA_DIR/.fullwatch.out" 2>/dev/null
}

cmd=$1

case "$cmd" in
  status)
    # 实时读，界面数据不受守护轮询间隔影响
    BP=$(read_bp)
    print_state ts
    if daemon_alive; then echo "DAEMON=1"; else echo "DAEMON=0"; fi
    echo "WATCH_RUNNING=$(watch_status)"
    ;;

  get)
    cat "$CONF"
    ;;

  set)
    k=$2; v=$3
    [ -z "$k" ] && { echo "ERR|missing key"; exit 1; }
    case "$k" in
      ENABLED)
        set_key ENABLED "$v"; load_conf
        if [ "$v" = "0" ]; then
          # 关总开关：先停本次充满的 watch（防它稍后又写回阈值），复位 MODE，
          # 再松开停充位（否则插电不充），最后彻底停掉所有进程省电
          full_watch_stop
          set_key MODE auto; MODE=auto
          smart_clear; write_bp 0
          stop_all
          echo "OK"
        else
          # 开总开关：停掉可能残留的本次充满 watch，不驻留，直接把阈值写进驱动
          full_watch_stop
          set_key MODE auto; MODE=auto
          reconcile
          echo "OK"
        fi
        ;;
      MODE|THRESHOLD_ON|THRESHOLD_OFF)
        set_key "$k" "$v"; load_conf; reconcile
        echo "OK"
        ;;
      POLL|CHECK_INTERVAL|BACKEND|SMART_MODE|FALLBACK|BOOTTIME|NOTIFY|NOTIFY_MODE)
        set_key "$k" "$v"; load_conf
        # v2.0.0-beta：通知相关配置已停用，不再唤醒 App
        echo "OK"
        ;;

      WATCH)
        # v2.0.0-beta：插拔监听已停用，不再执行 watch_start/stop
        case "$v" in
          1|0) set_key WATCH "$v"; echo "OK" ;;
          *) echo "ERR|WATCH 只能是 0 或 1"; exit 1 ;;
        esac
        ;;
      *)
        echo "ERR|unknown key"
        exit 1
        ;;
    esac
    ;;

  full)
    # 本次充满：只在已插电、总开关开时允许；清掉停充位，临时放开到充满。
    # 拔电由 bg-full-watch.sh（logcat 事件）恢复 auto + 阈值，然后自己退出。
    [ "$ENABLED" = "1" ] || { echo "ERR|总开关未开"; exit 1; }
    if ! on_charger; then
      echo "ERR|未插电，本次充满无意义"
      exit 1
    fi
    smart_present || { echo "ERR|设备不支持 smart_chg"; exit 1; }
    full_watch_stop
    if ! smart_clear; then
      echo "ERR|解除停充失败"
      exit 1
    fi
    set_key MODE full; MODE=full
    write_bp 0
    setsid "$MODDIR/bin/bg-full-watch.sh" >/dev/null 2>&1 < /dev/null &
    logi "ctl full: stop cleared, full-watch started"
    echo "OK"
    ;;

  auto)
    # 恢复自动：取消本次充满（杀掉 watch），按阈值写回驱动。
    full_watch_stop
    set_key MODE auto
    load_conf
    reconcile
    batt_info
    echo "OK"
    ;;

  pps)
    # v1.9.2 插电前预置公版 PPS：未插电时可反复切换(写1启用/写0退出)，插电后锁死。
    [ -w "$QB/pd_verifed" ] || { echo "ERR|设备不支持 pd_verifed 节点"; exit 1; }
    if on_charger; then
      echo "ERR|充电中不可更改，请先拔电"
      exit 1
    fi
    _old=$(cat "$QB/pd_verifed" 2>/dev/null)
    case "$_old" in 1) _new=0; _msg="已退出公版 PPS" ;; *) _new=1; _msg="已预置，插电后生效" ;; esac
    echo "$_new" > "$QB/pd_verifed" 2>/dev/null
    logi "PPS preset toggle: $_old -> $_new (unplugged)"
    echo "$(date '+%m-%d %H:%M:%S') preset toggle $_old->$_new (unplugged)" >> "$DATA_DIR/pps_manual.log" 2>/dev/null
    echo "OK|$_msg"
    ;;

  boot)
    # 开机入口（v2.0.0-beta）：只做一次性写入，不拉起任何常驻进程
    stop_all
    if [ "$ENABLED" != "1" ]; then
      smart_clear; write_bp 0
      echo "OK|disabled"
      exit 0
    fi
    # 本次充满是临时会话状态；重启后没有 watch 了，自动复位为 auto
    if [ "$MODE" = "full" ]; then
      set_key MODE auto; MODE=auto
    fi
    reconcile
    echo "OK"
    ;;

  pause)
    # 通知卡片上的「停止」：恢复充电 + 本次豁免，拔电即解除。
    # smart_clear 中间要停 3 秒（只写一次解不干净），同步等的话：
    #   磁贴/通知按钮要 3 秒多才有反应，App 前台点还可能顶到广播 10 秒上限被判无响应。
    # 这里先写 0x2 立即返回，第二次写 0 交给脱离进程组的子进程 3 秒后完成。
    smart_present && {
      write_node "$SMART_CHG" 0x2
      setsid sh -c "sleep 3; echo 0 > '$SMART_CHG' 2>/dev/null" >/dev/null 2>&1 < /dev/null &
    }
    write_bp 0
    : > "$DATA_DIR/.pause"
    echo "OK"
    ;;

  resume)
    # 通知卡片上的「开启」：只是解除本次豁免，交回自动裁决。
    rm -f "$DATA_DIR/.pause"
    full_watch_stop
    set_key MODE auto
    load_conf
    reconcile
    echo "OK"
    ;;

  stop)
    # 彻底停止（关总开关 / 排障用）
    full_watch_stop
    set_key MODE auto; MODE=auto
    smart_clear; write_bp 0
    stop_all
    echo "OK"
    ;;

  toggle)
    # 两态：本次充满(full) ↔ 恢复自动(auto)
    case "$MODE" in
      full) sh "$0" auto ;;
      *)    sh "$0" full ;;
    esac
    ;;

  log)
    n=${2:-40}
    tail -n "$n" "$LOGFILE" 2>/dev/null
    ;;

  restart)
    # v2.0.0-beta：没有守护可重启，改为按当前配置重新写一次驱动节点
    reconcile
    echo "OK"
    ;;

  *)
    echo "ERR|unknown command: $cmd"
    exit 1
    ;;
esac
