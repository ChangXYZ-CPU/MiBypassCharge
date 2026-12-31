#!/system/bin/sh
# bg-ctl.sh — 控制接口（WebUI 调用）
#
#   status            输出实时状态（直接读 sysfs，不是旧文件）
#   get               输出配置
#   set KEY VALUE     改配置
#   boot              开机一次性应用限值（service.sh 调；重启会把本次充满复位为 auto）
#   reassert          开机延时校正：smart_chg 被驱动/安全中心清零时重写（不打断本次充满）
#   fastnotify get|set N|reset|off  读写/恢复默认(20%)/关闭 安全中心「快充加速通知」
#   heal              一次性去闪复位（night→smart 序列，不常驻、不改默认逻辑）
#   full              本次充满：插电时清掉停充位，拉起拔电事件 watch（MODE=full）
#   auto              恢复自动（按钮「恢复自动」/ 取消本次充满），按阈值裁决
#   stop              彻底停止并松开停充位（排障用）
#   pause             旧壳 App 通知按钮兼容：本次恢复充电（2.0 通知已关闭）
#   resume            旧壳 App 通知按钮兼容：解除本次退出，回到自动
#   log [n]           日志尾部
#
# v2.0.0：后台守护 / 监听 / 通知不再随模块提供，只保留一次性写驱动节点。
#   总开关开 = 写 smart_chg 阈值后交给驱动自行维持；关 = 两步复位恢复充电。
#   「本次充满」是临时单次事件：清掉停充位 + 一个 logcat 拔电 watch；拔电即恢复 auto。

MODDIR=${MODDIR:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}
. "$MODDIR/bin/bg-lib.sh"

# 如果自己是 WebUI(ksu.exec) 拉起来的，先脱离管理器 app 进程组（fork 子进程前做）。
cg_escape

load_conf
find_bat
batt_info

ONCH=0
on_charger && ONCH=1

# 改完配置后按新配置校正一次停充位。
# v2.0.0：没有守护轮询，驱动自己到点停、按自带窄迟滞补电；
# 这里只负责把阈值/当前电量一次性写进 smart_chg（拔电时也写，驱动保持到下次插电）。
reconcile() {
  if [ "$ENABLED" != "1" ]; then
    smart_clear; write_bp 0
    write_node "$NIGHT_CHARGING" 0
  elif [ "$MODE" = "full" ]; then
    # 本次充满中：不要写阈值把停充位又立起来；等拔电 watch 恢复 auto
    write_bp 0
    write_node "$NIGHT_CHARGING" 0
  else
    write_node "$NIGHT_CHARGING" 0
    _lv=$THRESHOLD_ON
    [ -z "$_lv" ] && _lv=80
    [ "$_lv" -lt 20 ] 2>/dev/null && _lv=20
    [ "$_lv" -gt 100 ] 2>/dev/null && _lv=100
    if smart_set "$_lv"; then write_bp 1; else write_bp 0; fi
  fi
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
    # 实时读 sysfs
    BP=$(read_bp)
    print_state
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
          # 再松开停充位（否则插电不充）
          full_watch_stop
          set_key MODE auto; MODE=auto
          smart_clear; write_bp 0
          write_node "$NIGHT_CHARGING" 0
          echo "OK"
        else
          # 开总开关：停掉可能残留的本次充满 watch，不驻留，直接把阈值写进驱动
          full_watch_stop
          set_key MODE auto; MODE=auto
          reconcile
          echo "OK"
        fi
        ;;
      THRESHOLD_ON)
        set_key "$k" "$v"; load_conf; reconcile
        echo "OK"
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
    # 开机入口（v2.0.0）：只做一次性写入，不拉起任何常驻进程
    full_watch_stop
    if [ "$ENABLED" != "1" ]; then
      smart_clear; write_bp 0
      write_node "$NIGHT_CHARGING" 0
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

  reassert)
    # 开机后驱动/安全中心还会初始化，可能把刚写的 smart_chg 清零。
    # 这里只在「总开关开 + auto + 节点归零」时重写一次，不改配置、不碰 full watch。
    if [ "$ENABLED" != "1" ] || [ "$MODE" != "auto" ]; then exit 0; fi
    _now=$(rd "$SMART_CHG")
    case "$_now" in ''|0|0x0) ;; *) exit 0 ;; esac
    write_node "$NIGHT_CHARGING" 0
    _lv=$THRESHOLD_ON
    [ -z "$_lv" ] && _lv=80
    [ "$_lv" -lt 20 ] 2>/dev/null && _lv=20
    [ "$_lv" -gt 100 ] 2>/dev/null && _lv=100
    if smart_set "$_lv"; then write_bp 1; else write_bp 0; fi
    echo "OK|reassert $_lv"
    ;;

  fastnotify)
    # 安全中心「快充加速通知」：电量下限 10~100、reset 默认 20、off 关闭通知
    case "$2" in
      get) echo "FAST_TH=$(fast_th_get)"; echo "FAST_NOTI=$(fast_noti_get)" ;;
      set) v=$3
           fast_th_set "$v" || { echo "ERR|需要 10-100 的整数"; exit 1; }
           echo "OK|$(fast_th_get)" ;;
      reset)
           # 恢复系统默认 20%：只走 content call，不删 xml、不重启安全中心。
           # 真删键必须重启安全中心才能清掉内存 SP 缓存，而重启会清零 smart_chg
           # 导致停充位丢失、直接充满（2026-12-27 实测），代价不可接受。
           fast_th_set 20 || { echo "ERR|恢复默认失败"; exit 1; }
           echo "OK|default" ;;
      off) fast_noti_set 0
           echo "OK|off" ;;
      *) echo "ERR|unknown fastnotify op"; exit 1 ;;
    esac
    ;;

  heal)
    # 一次性去闪复位（2026-12-27 实测）：两步清 smart_chg 再按阈值写回（约 3 秒），
    # 让驱动退出 PPS 高压振荡；不碰 night_charging、不常驻、不改默认停充逻辑。
    [ "$ENABLED" = "1" ] || { echo "ERR|总开关未开"; exit 1; }
    [ "$MODE" != "full" ] || { echo "ERR|本次充满中"; exit 1; }
    smart_clear || { echo "ERR|解除停充失败"; exit 1; }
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
    # 彻底停止并松开停充位（排障用）
    full_watch_stop
    set_key MODE auto; MODE=auto
    smart_clear; write_bp 0
    write_node "$NIGHT_CHARGING" 0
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

  *)
    echo "ERR|unknown command: $cmd"
    exit 1
    ;;
esac
