#!/system/bin/sh
# bg-daemon.sh — 守护主循环
#
# 执行层是 smart_chg 掩码（驱动级停充），失败退 night_charging；不用 input_suspend（硬断充非旁路）。
# 驱动自己保持状态，所以稳态不重写；只有连续几十秒"明显在充电"才补写一次。
#
# 省电（v1.5+）：轮询间隔按场景自适应，不再死守 3 秒
#   旁路中 / 快到阈值 → POLL（3s）   要精确停充、要发现拔线
#   插着电、离阈值还远 → POLL×5（15s） 电量涨得慢
#   没插电           → POLL×20（60s） 这时什么都做不了，只需发现"插上了"
#
# 唤醒（v1.5+）：WebUI 改配置会发 SIGUSR1，nap 立刻被打断重新裁决，
# 不用等睡满一个周期。
#
# 教训（v1.6.1）：停充位 smart_chg 是"粘"的，拔电也不清。曾试过拔电时把它
# 保留成"充到阈值停"，结果关掉开关后没人去松开它，手机在 79% 一直不充电。
# 现在：拔电照旧清 0；功能关闭 / force_off 每轮都确认它是松开的。

MODDIR=${MODDIR:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}
. "$MODDIR/bin/bg-lib.sh"
cg_escape

# 版本号从 module.prop 读，不再硬编码（以前写死 v1.7.2 导致升级后日志显示旧版本）
MODVER=$(awk -F= '/^version=/{print $2}' "$MODDIR/module.prop" 2>/dev/null | tr -d '\r')
[ -n "$MODVER" ] || MODVER=unknown

load_conf
find_bat
batt_info

BP=$(read_bp)
TICK=0
STRIKES=0
BACKOFF=0
LAST_STATUS=""
# 初始化为"当前阈值"，这样启动后的第一轮不会误触发重裁决。
# 重裁决只应该由"用户改了阈值"触发；否则启动时电量刚好在阈值下一格（79/80），
# 会被判成"该充电"，和驱动的补电行为打架，变成 79↔80 反复横跳。
LAST_EN=$THRESHOLD_ON
LAST_DI=$THRESHOLD_OFF
LAST_SMART=""
LAST_IDLE=""
BOOT_TICKS=0
SLEEP_PID=""

# 连续多少个 tick 都在"明显充电"才认为停充位真被抢回去了。
# 原本是 2：80% 附近掉一格再补电属于驱动正常行为，不想一充就补写。
# 但旁路中一轮现在是 2×CHECK_INTERVAL（120→240 秒），2 轮要等 8 分钟，
# 历史实测被抢回时电流能到 11.5A，8 分钟白充太多，故改为 1 轮（最坏 4 分钟）。
# 代价：偶发的一次补电也会触发一次重写——do_on 是幂等的，只是多写一次节点。
REASSERT_TICKS=${REASSERT_TICKS:-1}

VERIFY_ON_TRIES=${VERIFY_ON_TRIES:-8}      # 8×2s = 16s 等它停
VERIFY_OFF_TRIES=${VERIFY_OFF_TRIES:-12}   # 12×2s = 24s 等它重新充

echo $$ > "$DATA_DIR/daemon.pid"

# 退出必须做的事：驱动状态是"粘"的，守护走了还压着 smart_chg，
# 手机就会一直不充电（比功能失效严重得多）。
# 同时提醒：INT/TERM 要显式 exit，否则 trap 跑完循环还在继续。
on_exit() {
  _rc=$?
  if [ -n "$SLEEP_PID" ]; then kill "$SLEEP_PID" 2>/dev/null; fi
  if [ "$BP" = "1" ]; then
    logi "=== daemon exit pid=$$ rc=$_rc → 复位停充位(backend=$BACKEND) ==="
    case "$BACKEND" in
      night_charging) night_clear ;;
      *)              smart_clear ;;
    esac
    write_bp 0
  else
    logi "=== daemon exit pid=$$ rc=$_rc ==="
  fi
}
trap on_exit EXIT
trap 'exit 0' INT TERM

# 可被打断的等待：WebUI 改完配置会发 SIGUSR1。
# 注意它只是"锦上添花"——mksh 在 wait 子进程时用 sigsuspend，信号会被屏蔽，
# 所以改配置能不能立刻生效，真正靠的是 bg-ctl.sh 在 set 之后自己校正一次。
trap 'if [ -n "$SLEEP_PID" ]; then kill "$SLEEP_PID" 2>/dev/null; fi' USR1

nap() {
  _want=${1:-$IV}
  [ "$_want" -ge 1 ] 2>/dev/null || _want=1
  # 短睡（快档 6/12 秒）或 BOOTTIME=0：单次 sleep，与老版本一致。
  if [ "$BOOTTIME" != "1" ] || [ "$_want" -le 15 ]; then
    sleep "$_want" &
    SLEEP_PID=$!
    wait "$SLEEP_PID" 2>/dev/null
    SLEEP_PID=""
    return
  fi
  # BOOTTIME=1：sleep 只数"清醒时间"，深睡时 120/240 秒会被拉得很长；
  # 改成按 1/4 切段（120→30、240→60），每段醒来用 /proc/uptime 核对墙钟，到点立刻结束。
  # 段长 = 两个检查点之间的最大空档，也就是最坏睡过头的量。
  _step=$(( _want / 4 ))
  [ "$_step" -lt 5 ] && _step=5
  read -r _u0 _ < /proc/uptime
  _u0=${_u0%%.*}
  while :; do
    sleep "$_step" & SLEEP_PID=$!
    wait "$SLEEP_PID" 2>/dev/null
    _rc=$?
    SLEEP_PID=""
    [ "$_rc" -gt 128 ] && return                     # 被 watch / USR1 叫醒
    read -r _u1 _ < /proc/uptime
    [ $(( ${_u1%%.*} - _u0 )) -lt "$_want" ] || return
  done
}

logi "=== daemon start $MODVER pid=$$ backend=$BACKEND mode=$MODE thr=$THRESHOLD_ON/$THRESHOLD_OFF poll=$POLL ==="

# 启动时无条件重置 BP，让主循环按当前电量重新裁决：
# bp_on 只是我们自己的记账，而 smart_chg 是驱动级状态，进程退出时被 on_exit 清掉后，
# 重启读到的 bp_on=1 就是"假旁路" —— 界面说旁路中，实际 smart_chg=0 在快充。
# 重启多写一次 smart_chg 没有副作用，比漏停充强得多。
BP=0; write_bp 0
# night_charging 是驱动级粘滞状态（跟 smart_chg 一样），上次若用它旁路中退出，
# 节点会留 1 导致重启后"BP=0 但实际被停充"。启动无条件清一次。
night_clear

wait_stopped() {
  i=0
  while [ "$i" -lt "$1" ]; do
    sleep 2
    batt_info
    is_stopped && return 0
    i=$((i + 1))
  done
  return 1
}

wait_charging() {
  i=0
  while [ "$i" -lt "$1" ]; do
    sleep 2
    batt_info
    is_charging && return 0
    i=$((i + 1))
  done
  return 1
}

do_on() {
  batt_info
  lvl=$(smart_target_level)
  if smart_set "$lvl" && wait_stopped "$VERIFY_ON_TRIES"; then
    BP=1; write_bp 1
    logi "BP ON smartchg level=$lvl now=$LEVEL cur=$CUR"
    return 0
  fi
  # 坑（v1.9.0 实测）：smart_set 成功但 wait_stopped 失败时，停充位已经写进驱动，
  # 这里直接 return 会让 smart_chg 卡在非 0 —— 电量没到阈值就不充电了（看起来像旁路）。
  # 必须回滚：清掉刚写的停充位。用 setsid 脱离进程组，避免 smart_clear 的 sleep 3
  # 阻塞守护一轮；下次 do_on 会重新写。
  setsid sh -c ". '$MODDIR/bin/bg-lib.sh'; smart_clear" >/dev/null 2>&1 < /dev/null &
  logi "smart_set no effect (cur=$CUR status=$STATUS) → 回滚停充位"
  if [ "$FALLBACK" != "1" ]; then return 1; fi

  # fallback 1：night_charging（厂商夜间充电，真旁路、电池静置）。
  # 只在 >=80% 时试——实测 <80% 写 1 无效（一路满速充到 80 才停），
  # 那时写入只会造成"延迟生效"，不如直接失败等下一轮。
  if [ "$LEVEL" -ge 80 ] 2>/dev/null && night_present; then
    if night_set && wait_stopped "$VERIFY_ON_TRIES"; then
      BACKEND=night_charging
      save_conf
      BP=1; write_bp 1
      logi "fallback: night_charging=1 (厂商夜间充电旁路, lv=$LEVEL)"
      return 0
    fi
    night_clear
  fi

  # 不再退 input_suspend：那是硬断充（status=Discharging、手机吃电池），不是旁路，
  # 实测体验很差。smart_chg 和 night_charging 都失败就等下一轮重试。
  return 1
}

do_off() {
  case "$BACKEND" in
    night_charging)
      night_clear
      BACKEND=smartchg; save_conf
      ;;
    *)
      smart_clear
      ;;
  esac

  BP=0; write_bp 0

  # 拔了电就别等它"充上"了（拔着电永远等不到，会白等 20 多秒）
  if ! on_charger; then
    logi "BP OFF (unplugged) level=$LEVEL"
    return 0
  fi

  if wait_charging "$VERIFY_OFF_TRIES"; then
    logi "BP OFF level=$LEVEL cur=$CUR (charging resumed)"
  else
    logi "BP OFF but not charging yet (cur=$CUR status=$STATUS) → 再补一次"
    smart_clear
    sleep 4
    batt_info
  fi
  return 0
}

# 下一次睡多久。核心思路：smart_chg 是驱动级的「充到 X 停」，
# 插上电后驱动自己就按它执行，守护不需要守着 —— 所以空闲时可以把间隔拉得很长。
# 直接算进 IV，不要用 $(next_interval) —— 命令替换每轮 fork 一次，26ms 白花
next_interval() {
  # CHECK_INTERVAL = 平时巡检秒数（界面直接填），5~120
  _p=$CHECK_INTERVAL
  [ "$_p" -ge 5 ] 2>/dev/null || _p=30
  [ "$_p" -gt 120 ] && _p=120
  # 快档：临界/开机，最小 3 秒（保证精确停在阈值上）
  _fast=$(( _p / 10 ))
  [ "$_fast" -lt 3 ] && _fast=3
  # 开机后头 5 轮用快档（5×12s ≈ 1 分钟）：PD 还没协商完，容易误判"没插电"。
  # 只覆盖开机最初这段，不是"保护 30 次"；超过就按正常节奏走。
  if [ "$BOOT_TICKS" -le 5 ]; then IV=$_fast; return; fi
  # 没插电 / 功能关：2× 周期只在 watch 活着时成立（插拔会被 logcat 叫醒）。
  # watch 关了就没有任何事件源了，只能靠巡检，这时用 1× 保证一分钟内能响应。
  if [ "$ENABLED" != "1" ] || [ "$ONCH" != "1" ]; then
    if [ "$MODE" = "force_on" ]; then IV=$_fast
    elif [ "${WATCH:-1}" = "1" ]; then IV=$((_p * 2))
    else IV=$_p
    fi
    return
  fi
  # 已「本次退出」：不旁路，也没必要盯着阈值，走两倍周期
  if [ -f "$DATA_DIR/.pause" ]; then IV=$((_p * 2)); return; fi
  # 已在旁路中：用 1× 正常周期（用户 2026-12-03 要求，原先 2× 会让拔线/阈值变动响应慢一倍）。
  # 注意这时候 LEVEL 通常正好等于 THRESHOLD_ON，_d=0 还会命中下面的快档窗口，
  # 所以必须先判 BP，否则旁路期间会一直按快档醒着。
  if [ "$BP" = "1" ]; then
    if [ "$MODE" != "force_on" ]; then _d=$(( THRESHOLD_ON - LEVEL )); fi
    IV=$_p
    return
  fi
  if [ "$MODE" != "force_on" ]; then
    _d=$(( THRESHOLD_ON - LEVEL ))
    # 快档窗口 = 阈值前 10 格电。窗口必须**明显大于**"睡一觉能涨的量"，
    # 否则会整段跳过：CHECK_INTERVAL=120、约 2.5%/min 时一觉涨 5 格，
    # 旧的 3 格窗口（77~80）被跨过去后快档一次都没生效，实测冲到 84 才停。
    # 旁路中已在上面 return，这里不会命中。
    if [ "$_d" -ge 0 ] 2>/dev/null && [ "$_d" -le 10 ] 2>/dev/null; then
      IV=$_fast; return
    fi
  fi
  IV=$_p                                                       # 旁路中/插电中段
}

while true; do
  # KernelSU 里"禁用"模块不会跑 uninstall.sh，只能靠这里自己退出并放开充电
  if [ -f "$MODDIR/disable" ]; then
    logi "检测到 disable 标记 → 恢复充电并退出"
    if [ "$BP" = "1" ]; then
      case "$BACKEND" in
        night_charging) night_clear ;;
        *)              smart_clear ;;
      esac
      write_bp 0; BP=0
    fi
    break
  fi

  load_conf
  find_bat
  batt_info

  ONCH=0
  on_charger && ONCH=1
  # 插拔变化也推给壳 App（系统的 POWER_CONNECTED 广播在 MIUI 上会被拦）
  if [ "${LAST_ONCH:-x}" != "$ONCH" ]; then
    LAST_ONCH=$ONCH
    # 拔电瞬间 usb/online 可能还没落 0，让 App 自己读状态会读到"还插着"，
    # 结果画出一张"未旁路"的卡片留在通知栏。拔电就直接告诉它撤销。
    if [ "$ONCH" = "1" ]; then
      wake_app io.github.mibypasscharge.CHECK
    else
      wake_app io.github.mibypasscharge.UNPLUG
      reap_app
    fi
  fi

    # 恢复值必须明显低于开启值
  if [ "$THRESHOLD_OFF" -ge "$THRESHOLD_ON" ] 2>/dev/null; then
    THRESHOLD_OFF=$((THRESHOLD_ON - 5))
  fi

  # 功能关闭 / 强制充电：必须保证停充位是松开的。
  # 踩过的坑：拔电时把 smart_chg 留成「充到 80 停」，插上电后又关掉开关，
  # 结果没有任何地方去清它 —— 手机一直不充电（79% 卡了半天）。
  if [ "$ENABLED" != "1" ] || [ "$MODE" = "force_off" ]; then
    if [ "$LAST_SMART" != "off" ]; then
      smart_clear
      LAST_SMART="off"
      logi "停充位已松开（ENABLED=$ENABLED MODE=$MODE）"
    fi
  fi

  # force_off 是「一键恢复充电」用的，充满后自动交回 auto，不用用户再管
  if [ "$MODE" = "force_off" ] && [ "$LEVEL" -ge 100 ] 2>/dev/null; then
    set_key MODE auto; MODE=auto
    logi "force_off 已充满 -> 回到 auto"
  fi

  # ---- 决策 ----
  if [ "$ENABLED" != "1" ]; then
    WANT=0
  else
    case "$MODE" in
      force_on)
        WANT=1
        ;;
      force_off)
        WANT=0
        ;;
      *)
        if [ "$ONCH" != "1" ]; then
          WANT=0
        elif [ "$THRESHOLD_ON" != "$LAST_EN" ] || [ "$THRESHOLD_OFF" != "$LAST_DI" ]; then
          # 阈值刚被改过 / 刚启动 / 刚插电：按当前电量直接裁决，不走滞回区。
          # 否则把停止阈值调到当前电量之上后，会一直卡在死区里不动。
          if [ "$LEVEL" -ge "$THRESHOLD_ON" ] 2>/dev/null; then WANT=1; else WANT=0; fi
        elif [ "$LEVEL" -ge "$THRESHOLD_ON" ] 2>/dev/null; then
          WANT=1
        elif [ "$LEVEL" -le "$THRESHOLD_OFF" ] 2>/dev/null; then
          WANT=0
        else
          WANT=$BP          # 滞回区：维持现状
        fi
        ;;
    esac
  fi
  LAST_EN=$THRESHOLD_ON
  LAST_DI=$THRESHOLD_OFF

  # 「本次退出」（通知卡片上的退出）：.pause 存在就强制松手，拔电自动解除。
  # 语义是"这次不旁路，下次插上电照常按阈值工作"，所以不能靠改 MODE 或关 ENABLED。
  if [ -f "$DATA_DIR/.pause" ]; then
    if [ "$ONCH" = "1" ]; then
      WANT=0
    else
      rm -f "$DATA_DIR/.pause"
      logi "已拔电，解除本次退出（.pause）"
    fi
  fi

  # 没插电就没必要维持旁路
  if [ "$ONCH" != "1" ] && [ "$MODE" != "force_on" ]; then
    WANT=0
  fi

  TICK=$((TICK + 1))
  BOOT_TICKS=$((BOOT_TICKS + 1))

  # ---- 执行 ----
  if [ "$WANT" = "1" ] && [ "$BP" != "1" ]; then
    if [ "$BACKOFF" -gt 0 ]; then
      BACKOFF=$((BACKOFF - 1))
    elif ! do_on; then
      BACKOFF=6
      logi "do_on failed, backoff 6 ticks"
    fi
  elif [ "$WANT" = "0" ] && [ "$BP" = "1" ]; then
    do_off
  elif [ "$WANT" = "1" ] && [ "$BP" = "1" ]; then
    if is_charging; then
      STRIKES=$((STRIKES + 1))
      if [ "$STRIKES" -ge "$REASSERT_TICKS" ]; then
        logi "reassert: charging $STRIKES ticks (cur=$CUR level=$LEVEL) → rewrite"
        do_on >/dev/null 2>&1
        STRIKES=0
      fi
    else
      STRIKES=0
    fi
  fi

  # 状态变化时记一笔
  if [ "$LAST_STATUS" != "$STATUS" ]; then
    LAST_STATUS=$STATUS
    logi "status -> $STATUS level=$LEVEL cur=$CUR"
  fi

  # 通知自愈：MIUI 划后台会连 App 进程带通知一起清掉。
  # 每轮轮询"顺便"查一次（不另加计数），插电 + NOTIFY 开着但通知 id=1001 不在 → 广播重发。
  if [ "$NOTIFY" = "1" ] && [ "$ONCH" = "1" ] && ! notif_alive; then
    logi "通知不见了 → wake_app 重发"
    wake_app io.github.mibypasscharge.CHECK force
  fi

  next_interval
  nap "$IV"
done
