#!/system/bin/sh
# bg-lib.sh — 旁路供电公共函数库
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
NIGHT_CHARGING=$QB/night_charging   # 独立停充通道（≥80% 生效，不触发 PPS 降档振荡）
PD_VERIFIED=$QB/pd_verifed          # v1.9.2 公版 PPS 预置标志

DEFAULT_CONF='ENABLED=1
MODE=auto
THRESHOLD_ON=80
NOTIFY=0'

[ -f "$CONF" ] || printf '%s\n' "$DEFAULT_CONF" > "$CONF"

load_conf() {
  . "$CONF" 2>/dev/null
  [ -z "$ENABLED" ] && ENABLED=1
  [ -z "$MODE" ] && MODE=auto
  [ -z "$THRESHOLD_ON" ] && THRESHOLD_ON=80
  # 2.0.0：MODE 只有 auto 和临时的 full（本次充满）。
  # 老版本的 force_on / force_off（手动旁路/手动充电）统一归一到 auto。
  case "$MODE" in
    auto|full) _mig=0 ;;
    *) MODE=auto; _mig=1 ;;
  esac
  # 2.0 已不再提供通知；NOTIFY 只给壳 App 读（保持 0，避免它打开时弹通知）。
  if [ "$NOTIFY" != "0" ]; then
    NOTIFY=0
    _mig=1
  fi
  # 老版本遗留的配置键第一次读到时重写成精简配置（只保留 4 个键）。
  if [ "$_mig" = "1" ] || grep -qE '^(THRESHOLD_OFF|POLL|CHECK_INTERVAL|WATCH|BACKEND|SMART_MODE|FALLBACK|BOOTTIME|NOTIFY_MODE)=' "$CONF" 2>/dev/null; then
    save_conf
  fi
}

save_conf() {
  {
    echo "ENABLED=$ENABLED"
    echo "MODE=$MODE"
    echo "THRESHOLD_ON=$THRESHOLD_ON"
    echo "NOTIFY=0"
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
# 刷满（还多一次 flash 写）。默认不记成功日志；失败一律记录。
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

smart_present() { [ -e "$SMART_CHG" ] && [ -w "$SMART_CHG" ]; }

smart_set() {          # $1 = 停充电量
  smart_present || return 1
  v=$(printf '0x%x' $(( ($1 << 16) | 3 )) 2>/dev/null)
  [ -z "$v" ] && return 1
  write_node "$SMART_CHG" "$v" || return 1
  logi "smart_set $v (level=$1)"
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

read_bp() { if [ -f "$BPFILE" ]; then cat "$BPFILE" 2>/dev/null; else echo 0; fi; }
write_bp() {
  echo "$1" > "$BPFILE" 2>/dev/null
}

# ---------------- 安全中心「快充加速通知」电量下限 ----------------
# 该设置项在新版 HyperOS 被隐藏，但阈值仍存在安全中心自己的 remoteprovider
# (shared_prefs/remote_provider_preferences.xml) 里，m7.g.m() 每次插电握手读它：
#   当前电量 <= key_fast_charge_power_threshold 才弹「%dW快充加速」通知（默认 20）
# 本模块用 root 走官方 content call 接口读写，不直接改 xml（避免内存缓存覆盖）。
SC_URI='content://com.miui.securitycenter.remoteprovider'
fast_th_get() {
  # 先查键是否存在：不存在时返回 null（系统默认 20%），与显式设 20 区分
  _c=$(content call --uri "$SC_URI" --method callPreference --arg CONTAIN_KEY \
       --extra type:i:0 --extra key:s:key_fast_charge_power_threshold 2>/dev/null)
  case "$_c" in *CONTAIN_KEY=false*) echo null; return ;; esac
  _o=$(content call --uri "$SC_URI" --method callPreference --arg GET \
       --extra type:i:0 --extra key:s:key_fast_charge_power_threshold \
       --extra default:i:20 2>/dev/null)
  case "$_o" in
    *key_fast_charge_power_threshold=*)
      _v=${_o##*=}; _v=${_v%%[!0-9]*}
      case "$_v" in ''|*[!0-9]*) echo 20 ;; *) echo "$_v" ;; esac ;;
    *) echo null ;;
  esac
}
fast_th_set() {          # $1 = 10..100；同时确保通知开关为开
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "$1" -ge 10 ] && [ "$1" -le 100 ] || return 1
  content call --uri "$SC_URI" --method callPreference --arg SET \
    --extra type:i:0 --extra key:s:key_fast_charge_power_threshold \
    --extra value:i:"$1" >/dev/null 2>&1
  fast_noti_set 1
}
fast_noti_get() {        # 1=通知开（默认），0=通知关
  _c=$(content call --uri "$SC_URI" --method callPreference --arg CONTAIN_KEY \
       --extra type:i:1 --extra key:s:key_fast_charge_noti_enabled 2>/dev/null)
  case "$_c" in *CONTAIN_KEY=false*) echo 1; return ;; esac
  _o=$(content call --uri "$SC_URI" --method callPreference --arg GET \
       --extra type:i:1 --extra key:s:key_fast_charge_noti_enabled \
       --extra default:b:true 2>/dev/null)
  case "$_o" in *key_fast_charge_noti_enabled=false*) echo 0 ;; *) echo 1 ;; esac
}
fast_noti_set() {        # $1 = 0 关 / 1 开
  [ "$1" = "0" ] && _v=false || _v=true
  content call --uri "$SC_URI" --method callPreference --arg SET \
    --extra type:i:1 --extra key:s:key_fast_charge_noti_enabled \
    --extra value:b:"$_v" >/dev/null 2>&1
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
  echo "PD_VERIFIED=$(cat "$PD_VERIFIED" 2>/dev/null || echo 0)"
  echo "SMART_CHG=$(rd "$SMART_CHG")"
  echo "NIGHT_CHARGING=$(rd "$NIGHT_CHARGING")"
  return 0
}
