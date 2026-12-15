#!/system/bin/sh
# bg-lib.sh — 旁路供电守护公共函数库
#
# 停充走小米充电驱动的官方位：
#   /sys/class/qcom-battery/smart_chg = 0x{电量<<16 | 标志位}
#   标志位 0x3 = 导航模式 + 生效位（安全中心「导航断充保护」用的就是这个）
# 驱动自己保持该状态（拔插都不丢），所以稳态下不需要周期重申。
#
# 省电要点（v1.5）：每一轮都别再 fork 进程
#   实测（K70 / HZ=100，N=100 次）：
#     cat 一个属性           34 ms   ← 其中 26ms 只是 exec toybox cat
#     cat 6 个属性           39 ms
#     cat battery/uevent     72 ms   ← show 全量，反而更贵
#     read < 文件（内建）     1-3 ms  ← 只走 open/read/close，不 exec
#   所以全部改成 read < file，一轮 6 个属性 ~10ms，是原来的 1/15

MODDIR=${MODDIR:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}
SYS=${SYSFS_ROOT:-}
DATA_DIR=${DATA_DIR_OVERRIDE:-/data/adb/MiBypassCharge}
CONF=$DATA_DIR/config.conf
BPFILE=$DATA_DIR/bp_on
LOGFILE=$DATA_DIR/bypass.log

mkdir -p "$DATA_DIR" 2>/dev/null

# ---- 节点 ----
QB=$SYS/sys/class/qcom-battery
PS=$SYS/sys/class/power_supply
SMART_CHG=$QB/smart_chg
NIGHT_CHARGING=$QB/night_charging
PD_VERIFIED=$QB/pd_verifed          # v1.9.2 公版 PPS 预置标志

DEFAULT_CONF='ENABLED=1
MODE=auto
THRESHOLD_ON=80
THRESHOLD_OFF=75
POLL=3
CHECK_INTERVAL=30
WATCH=0
BACKEND=smartchg
SMART_MODE=3
FALLBACK=1
BOOTTIME=1
NOTIFY=0
NOTIFY_MODE=2'

[ -f "$CONF" ] || printf '%s\n' "$DEFAULT_CONF" > "$CONF"

load_conf() {
  . "$CONF" 2>/dev/null
  [ -z "$POLL" ] && POLL=3
  [ -z "$CHECK_INTERVAL" ] && CHECK_INTERVAL=30
  [ -z "$WATCH" ] && WATCH=0
  [ -z "$THRESHOLD_ON" ] && THRESHOLD_ON=80
  [ -z "$THRESHOLD_OFF" ] && THRESHOLD_OFF=70
  [ -z "$MODE" ] && MODE=auto
  [ -z "$ENABLED" ] && ENABLED=1
  [ -z "$BACKEND" ] && BACKEND=smartchg
  [ -z "$SMART_MODE" ] && SMART_MODE=3
  [ -z "$FALLBACK" ] && FALLBACK=1
  [ -z "$BOOTTIME" ] && BOOTTIME=1
  [ -z "$NOTIFY" ] && NOTIFY=0
  [ -z "$NOTIFY_MODE" ] && NOTIFY_MODE=2
  # v1.7.2 迁移：废弃"手动充电"(force_off)，老配置归一到 auto。
  # 用户关掉旁路总开关就等价于手动充电，不需要单独模式；
  # 留着它会让"恢复自动"按钮永远回不去（老版本卡死的就是这个）。
  if [ "$MODE" = "force_off" ]; then
    MODE=auto
    _mig=1
  else
    _mig=0
  fi
  # 2.0.0-beta：后台守护/监听/通知全部停用。
  # 旧配置里的 WATCH=1 / NOTIFY=1 强制关掉（只改一次），改之前留一份备份，
  # 回退 1.9.2 时可从 config.conf.bak-1.9.2 还原。
  if [ "$WATCH" != "0" ] || [ "$NOTIFY" != "0" ]; then
    [ -f "$CONF.bak-1.9.2" ] || cp -f "$CONF" "$CONF.bak-1.9.2" 2>/dev/null
    WATCH=0
    NOTIFY=0
    _mig=1
  fi
  # 老配置缺新字段时补写回去（否则界面读不到、升级后一直用默认值）
  # 缺键就补齐一次（否则 bg-ctl get 直接 cat 配置，看不到默认生效的项）。
  # BOOTTIME 是 v1.8.4 新增，老配置里没有，靠这条把默认值落进文件。
  if ! grep -q '^WATCH=' "$CONF" 2>/dev/null || ! grep -q '^CHECK_INTERVAL=' "$CONF" 2>/dev/null \
     || ! grep -q '^BOOTTIME=' "$CONF" 2>/dev/null \
     || ! grep -q '^NOTIFY=' "$CONF" 2>/dev/null || [ "$_mig" = "1" ]; then
    save_conf
  fi
}

save_conf() {
  {
    echo "ENABLED=$ENABLED"
    echo "MODE=$MODE"
    echo "THRESHOLD_ON=$THRESHOLD_ON"
    echo "THRESHOLD_OFF=$THRESHOLD_OFF"
    echo "POLL=$POLL"
    echo "CHECK_INTERVAL=$CHECK_INTERVAL"
    echo "WATCH=$WATCH"
    echo "BACKEND=$BACKEND"
    echo "SMART_MODE=$SMART_MODE"
    echo "FALLBACK=$FALLBACK"
    echo "BOOTTIME=$BOOTTIME"
    echo "NOTIFY=$NOTIFY"
    echo "NOTIFY_MODE=$NOTIFY_MODE"
  } > "$CONF"
}

set_key() {
  k=$1; v=$2
  if grep -q "^$k=" "$CONF" 2>/dev/null; then
    sed -i "s|^$k=.*|$k=$v|" "$CONF"
  else
    echo "$k=$v" >> "$CONF"
  fi
}

# 日志：每 40 条才检查一次行数（原来每条都 wc -l，白花 fork）
LOGN=0
logi() {
  echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOGFILE" 2>/dev/null
  LOGN=$((LOGN + 1))
  [ $((LOGN % 40)) -eq 0 ] || return 0
  n=$(wc -l < "$LOGFILE" 2>/dev/null)
  if [ "${n:-0}" -gt 400 ]; then
    tail -200 "$LOGFILE" > "$LOGFILE.tmp" 2>/dev/null && mv "$LOGFILE.tmp" "$LOGFILE"
  fi
}

# ---------------------------------------------------------------- 进程组自救
# 背景（2026-11-25 实测定位）：从 WebUI(ksu.exec) 拉起的进程会继承 KernelSU
# 管理器的 **app 进程组 cgroup**：
#   /sys/fs/cgroup/uid_<管理器uid>/pid_<管理器pid>/      ← cgroup v2 的进程组控制器
# 用户划掉 / force-stop 管理器时，Android 对那个目录写 cgroup.kill，整组 SIGKILL。
# 这一刀与 PPid(=1)、oom_adj(=-17)、SELinux 上下文(u:r:ksu:s0) 全都无关——那些
# 指标看着"拉满"也照样死，因为杀的是 cgroup 成员关系，不是进程本身。
# 开机由 ksud/service.sh 拉起的进程在 v2 根组 `/`，永远不会被这一刀扫到，这就是
# "别的模块没事" 的真正原因（与 native 还是 shell 无关）。
#
# 所以只要把自己写进 v2 根组，后面 fork 的子进程全部继承，就彻底脱离这一刀。
# v2 在这台机器上只挂了进程组控制器（内存/CPU 在 v1 的 /dev/memcg、/dev/cpuctl），
# 迁移不影响任何资源记账，也不影响 oom 评分。
#
# 必须在 fork 子进程之前调用（迁移只对当前进程生效，已存在的子进程不跟着走）。
#
# 默认静默：WebUI 每 3 秒轮询一次 status，每次都会调到这里，写日志会把 bypass.log
# 刷满（还多一次 flash 写）。只有真正拉起常驻链的 bg-supervise 传 loud，每次
# 只留一行明确的取证记录；失败一律记录，不管 loud 与否。
cg_escape() {
  _loud=${1:-}
  [ -w /sys/fs/cgroup/cgroup.procs ] || return 0
  _cg=
  while IFS= read -r _l; do
    case "$_l" in 0::*) _cg=${_l#0::} ;; esac
  done < /proc/self/cgroup
  case "$_cg" in
    */uid_*|*/pid_*) : ;;       # 在某个进程组里，需要搬
    *) return 0 ;;              # 已经在根组，什么都不做
  esac
  if echo $$ > /sys/fs/cgroup/cgroup.procs 2>/dev/null; then
    [ -n "$_loud" ] && logi "cgroup escape ok pid=$$: $_cg -> /"
  else
    logi "cgroup escape FAILED pid=$$: $_cg"
    return 1
  fi
}

rd() { cat "$1" 2>/dev/null; }

# 只认数字（允许前导 -），其它一律当 0。
# 结果写进全局 _N，不要用 $(chk ...) —— 命令替换本身 fork 一次，就把 read 省下的全吃回去了。
# 另外必须用 printf：echo "-154000" 在某些 shell 里会被当成选项，吐空串。
chk_set() {
  case "$1" in
    ''|-) _N=0 ;;
    -*) _t=${1#-}
        case "$_t" in ''|*[!0-9]*) _N=0 ;; *) _N="-$_t" ;; esac ;;
    *[!0-9]*) _N=0 ;;
    *) _N=$1 ;;
  esac
}

# 电池目录只找一次（原来每 tick 遍历 power_supply/* 并 cat type）
find_bat() {
  if [ -n "$BAT_DIR" ] && [ -r "$BAT_DIR/uevent" ]; then return 0; fi
  BAT_DIR=""
  for d in "$PS"/*; do
    [ -r "$d/type" ] || continue
    if [ "$(rd "$d/type")" = "Battery" ]; then BAT_DIR=$d; break; fi
  done
  [ -z "$BAT_DIR" ] && BAT_DIR=$PS/battery
}

# 功率：VOL(µV) × CUR(µA) / 1e12 = W
# 设备上的 sh 是 32 位算术（实测 4119000*403000 溢出成 2099623744），
# 所以先降到 mV / mA 再乘，最大 20000×12000=2.4e8，安全。
# mV×mA = µW；0.01W = 10000µW，四舍五入到 0.01W。
# current_now 负=充电，乘 -1 后：充电为正、放电为负（和 Scene 一致）
calc_power() {
  chk_set "$VOL"; _v=$_N
  chk_set "$CUR"; _c=$_N
  _v=$(( _v / 1000 ))
  _c=$(( _c / 1000 ))
  _p=$(( _v * _c * -1 ))
  _neg=""
  if [ "$_p" -lt 0 ]; then _neg="-"; _p=$(( _p * -1 )); fi
  _q=$(( (_p + 5000) / 10000 ))
  _r=$(( _q % 100 ))
  [ "$_r" -lt 10 ] && _r="0$_r"
  POWER="$_neg$(( _q / 100 )).$_r"
}

# 全部用 shell 内建 read + 重定向，不 fork（见文件头的实测数据）
batt_info() {
  LEVEL=""; STATUS=""; CUR=""; VOL=""; TMP=""
  read -r LEVEL  2>/dev/null < "$BAT_DIR/capacity"
  read -r STATUS 2>/dev/null < "$BAT_DIR/status"
  read -r CUR    2>/dev/null < "$BAT_DIR/current_now"
  read -r VOL    2>/dev/null < "$BAT_DIR/voltage_now"
  read -r TMP    2>/dev/null < "$BAT_DIR/temp"

  chk_set "$LEVEL"; LEVEL=$_N
  STATUS=${STATUS:-Unknown}
  chk_set "$CUR"; CUR=$_N
  chk_set "$VOL"; VOL=$_N
  chk_set "$TMP"; TMP=$_N
  calc_power
}

# 停充判定：电池电流接近 0
is_stopped() {
  _c=${CUR#-}
  case "$_c" in ''|*[!0-9]*) return 1 ;; esac
  [ "$_c" -lt 120000 ]
}

# 充电判定：明显在充电
is_charging() {
  case "$CUR" in
    -*) _c=${CUR#-}; case "$_c" in ''|*[!0-9]*) return 1 ;; esac
        [ "$_c" -gt 300000 ] ;;
    *) return 1 ;;
  esac
}

# 是否插着电：内建 read，usb.online 一次 1ms，再靠 VBUS / 状态字兜底
on_charger() {
  _on=""
  read -r _on 2>/dev/null < "$PS/usb/online"
  [ "$_on" = "1" ] && return 0

  # 旁路中 usb.online 偶尔短暂为 0，但 VBUS 还在
  _uv=""
  read -r _uv 2>/dev/null < "$PS/usb/voltage_now"
  chk_set "$_uv"
  [ "$_N" -gt 4000000 ] && return 0

  # 无线充 / 其它口兜底（K70 没有，留给别的机型；文件不存在时 read 直接失败，成本极低）
  for _p in ac wireless dc; do
    _on=""
    read -r _on 2>/dev/null < "$PS/$_p/online"
    [ "$_on" = "1" ] && return 0
  done

  case "$STATUS" in
    Charging*|Full*|"Not charging") return 0 ;;
  esac
  return 1
}

# ---------------- 节点写入串行化 ----------------
# 来自开源项目 bypass-charger v10.3.5 记录的真实事故（2026-11-10）：
# 守护进程和 WebUI 同时写同一个充电节点，触发厂商充电驱动内部死锁，
# 进程卡在 D 状态、杀不掉、插电不充。所以写节点一律 flock 串行化。
# 用 -n 非阻塞：拿不到锁就放弃本次写入（下一轮再试），绝不阻塞等锁。
LOCKFILE=$DATA_DIR/.node_lock

# $1=节点 $2=值
write_node() {
  [ -z "$1" ] && return 1
  [ ! -e "$1" ] && return 1
  (
    flock -n 9 || return 1
    echo "$2" > "$1" 2>/dev/null
  ) 9>"$LOCKFILE"
}

# ---------------- smart_chg 官方停充位 ----------------

# night_charging — 厂商"夜间充电"开关（兼容模式旁路）。
# 实测（K70 12-15）：写 1 在 <80% 时无效（继续满速充），到 80% 才停充；
# 写 0 立刻恢复。是真旁路（电池静置），
# 但阈值锁死 80%，所以只在 LEVEL>=80 时作为 smart_chg 失败后的兜底。
night_present() { [ -w "$NIGHT_CHARGING" ]; }
night_set()      { night_present || return 1; write_node "$NIGHT_CHARGING" 1; }
night_clear()    { night_present || return 1; write_node "$NIGHT_CHARGING" 0; }

smart_present() { [ -e "$SMART_CHG" ] && [ -w "$SMART_CHG" ]; }

smart_set() {          # $1 = 停充电量
  smart_present || return 1
  v=$(printf '0x%x' $(( ($1 << 16) | SMART_MODE )) 2>/dev/null)
  [ -z "$v" ] && return 1
  write_node "$SMART_CHG" "$v" || return 1
  logi "smart_set $v (level=$1 mode=$SMART_MODE)"
  return 0
}

smart_clear() {        # 实测：只写 0 有时解不掉，必须先 0x2 再 0
  smart_present || return 1
  # 两次写之间要放锁，否则别的进程这三秒全被挡住
  write_node "$SMART_CHG" 0x2
  sleep "${CLEAR_GAP:-3}"
  write_node "$SMART_CHG" 0
  logi "smart_clear done"
  return 0
}

# 该写多少"停充电量"：
#   auto     → THRESHOLD_ON（这时 LEVEL 已经 ≥ 阈值，写进去立刻生效）
#   force_on → 当前电量（用户点"立即旁路"时不管阈值，马上停）
smart_target_level() {
  case "$MODE" in
    force_on) lv=$LEVEL ;;
    *)        lv=$THRESHOLD_ON ;;
  esac
  [ -z "$lv" ] && lv=80
  [ "$lv" -lt 20 ] 2>/dev/null && lv=20
  [ "$lv" -gt 100 ] 2>/dev/null && lv=100
  echo "$lv"
}

read_bp() { if [ -f "$BPFILE" ]; then cat "$BPFILE" 2>/dev/null; else echo 0; fi; }
# 唤醒壳 App 刷新通知。
# MIUI 的 Greezer 会冻结 cached 进程并丢弃发给它的广播；先 am kill 掉这个冻结进程，
# 再发广播时系统会拉起一个干净进程，广播就不会被丢。
# App 是否在前台：oom_score_adj < 200 就是用户正看着的界面
app_in_foreground() {
  for _p in $(pidof io.github.mibypasscharge 2>/dev/null); do
    _a=$(cat "/proc/$_p/oom_score_adj" 2>/dev/null)
    [ -n "$_a" ] && [ "$_a" -lt 200 ] 2>/dev/null && return 0
  done
  return 1
}

wake_app() {
  _act=${1:-io.github.mibypasscharge.CHECK}
  _force=${2:-}
  (
    # daemon 一轮里 ONCH 变化 + write_bp 各调一次 wake_app，并发 am kill/broadcast
    # 会互相打架（一个 kill 掉另一个刚拉起的进程）导致通知不出。
    # 用 mkdir 做原子锁（toybox 的 flock 对子 shell fd 会报 Bad file descriptor）。
    _lock="$DATA_DIR/.wake.lockdir"
    # 自愈：子 shell 被杀会留下陈旧锁（实测卡过两天，导致所有唤醒被吞、通知不出）。
    # 锁目录 mtime 超过 10 秒视为失效，强清后重建。
    if [ -d "$_lock" ]; then
      _lm=$(stat -c %Y "$_lock" 2>/dev/null)
      case "$_lm" in ''|*[!0-9]*) _lm=0 ;; esac
      _ln=$(date +%s 2>/dev/null)
      if [ $((_ln - _lm)) -gt 10 ] 2>/dev/null; then rmdir "$_lock" 2>/dev/null; fi
    fi
    mkdir "$_lock" 2>/dev/null || exit 0
    # 3 秒内已唤醒过就合并掉重复请求
    _now=$(date +%s 2>/dev/null)
    _last=$(cat "$DATA_DIR/.wake_at" 2>/dev/null)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    # force（状态真变了）跳过去重：否则"插电→BP ON"两次 CHECK 里第二次被吞，
    # App 只看到旧状态（旁路已关闭），之后没有广播再来纠正。
    if [ "$_force" != "force" ] && [ $((_now - _last)) -lt 3 ] 2>/dev/null; then
      rmdir "$_lock" 2>/dev/null
      exit 0
    fi
    echo "$_now" > "$DATA_DIR/.wake_at" 2>/dev/null
    # 前台不 kill（避免闪退）；后台先 kill 再广播，绕开 Greezer 冻结丢广播
    if ! app_in_foreground; then
      am kill io.github.mibypasscharge >/dev/null 2>&1
      _i=0
      while [ "$_i" -lt 12 ]; do
        pidof io.github.mibypasscharge >/dev/null 2>&1 || break
        sleep 0.1
        _i=$((_i + 1))
      done
    fi
    am broadcast -a "$_act" -n io.github.mibypasscharge/.PowerReceiver >/dev/null 2>&1
    rmdir "$_lock" 2>/dev/null
  ) &
}

# 通知是否还在（壳 App 的常驻通知 id=1001）。MIUI 划后台会连进程带通知一起清，
# 用这个在守护轮询里检测，掉了就 wake_app 重发。
notif_alive() {
  dumpsys notification --noredact 2>/dev/null | grep -q 'io.github.mibypasscharge.*id=1001'
}

# 拔电后把 App 进程也收掉：通知已撤，留着只是占内存。
# 前台不动（用户正看着），只在后台 cached 状态才杀。
reap_app() {
  (
    # 前端用户正看着时不杀（避免闪退）；但之后退到后台就没人再触发 reap，
    # 所以延迟 30 秒补查一次：那会儿已在前台就放弃，退到后台就补杀。
    _kill_bg() {
      app_in_foreground && return 1     # 1 = 没杀（前台）
      for _p in $(pidof io.github.mibypasscharge 2>/dev/null); do
        kill -9 "$_p" 2>/dev/null
      done
      return 0                           # 0 = 已杀（或本来就没进程）
    }
    sleep 2
    _kill_bg && return 0
    # 上面没杀成（当时在前台）：30 秒后再看一眼，退到后台就补杀
    sleep 30
    _kill_bg
  ) &
}


write_bp() {
  echo "$1" > "$BPFILE" 2>/dev/null
}

# 守护是否活着：不能只看 kill -0（pid 会被复用），要认 /proc/<pid>/cmdline
daemon_alive() {
  [ -f "$DATA_DIR/daemon.pid" ] || return 1
  _d=$(cat "$DATA_DIR/daemon.pid" 2>/dev/null)
  [ -n "$_d" ] || return 1
  [ -r "/proc/$_d/cmdline" ] || return 1
  case "$(cat "/proc/$_d/cmdline" 2>/dev/null)" in
    *bg-daemon.sh*) return 0 ;;
  esac
  return 1
}

# 输出状态 KV 到 stdout（WebUI 的 status 直接用它，拿到的是实时值，不是旧文件）
print_state() {
  echo "LEVEL=$LEVEL"
  echo "STATUS=$STATUS"
  echo "CUR=$CUR"
  echo "VOL=$VOL"
  echo "TMP=$TMP"
  echo "POWER=$POWER"
  echo "BP=$BP"
  echo "MODE=$MODE"
  echo "ENABLED=$ENABLED"
  echo "ON_CHARGER=$ONCH"
  echo "BACKEND=$BACKEND"
  echo "PD_VERIFIED=$(cat "$PD_VERIFIED" 2>/dev/null || echo 0)"
  [ "$1" = "ts" ] && echo "TS=$(date +%s)"
  return 0
}
