#!/system/bin/sh
# charge-probe.sh — 充电状态一次性探针（只读，不写任何节点）
# 用法：MT 管理器里直接执行，或 su -c 'sh /sdcard/Download/ksu/probe.sh'
# 插电/拔电后各跑一次，对比 apdo_max / power_max / pdo2 判断充电器的协议能力。

# 自提权：MT 管理器等普通 shell 读不到 sysfs，自动转 su 重跑
[ "$(id -u)" = "0" ] || { exec su -c "sh $0" 2>/dev/null; }

QB=/sys/class/qcom-battery
rd() { cat "$1" 2>/dev/null | tr -d '\n'; }
hr() { echo "--------------------------------------------------"; }

hr
echo "充电探针  $(date '+%m-%d %H:%M:%S')"
hr
echo "【充电器协议节点】"

echo "  real_type    = $(rd $QB/real_type)   ← 当前协商协议：PD_PPS(公版PPS)/QC/Unknown(未插或未知)"

echo "  apdo_max     = $(rd $QB/apdo_max)    ← 充电器 PPS 档功率上限(W)；拔电默认 33，插电变头的真实值"

echo "  power_max    = $(rd $QB/power_max)   ← 系统认定的功率档(W)；灵动岛「XXW MAX」就显示这个数"

pdo=$(rd $QB/pdo2)
case "$pdo" in ''|*[!0-9a-fA-F]*) pdo=0 ;; esac
d=$((16#$pdo))
vraw=$(( (d >> 10) & 1023 ))
iraw=$(( d & 1023 ))
mv=$(( vraw * 50 ))
ma=$(( iraw * 10 ))
if [ "$mv" -gt 0 ] 2>/dev/null; then
  dec="$(awk "BEGIN{printf \"%.1fV %.2fA = %.1fW\", $mv/1000, $ma/1000, $mv/1000*$ma/1000}")"
else
  dec="(无 PDO，未插电)"
fi
echo "  pdo2         = $pdo  ← 固定 PDO 第2档原始值(hex)"
echo "    解码        = $dec       ← 按 USB PD 格式解出的电压/电流(电压=位[19:10]×50mV, 电流=位[9:0]×10mA)"

echo "  adapter_svid = $(rd $QB/adapter_svid)   ← 充电器厂商 VID (2717=小米/紫米生态链)"

echo "  adapter_id   = $(rd $QB/adapter_id) ← 充电器产品 ID，区分具体型号"

echo "  pd_verifed   = $(rd $QB/pd_verifed)  ← 公版 PPS 解锁标志：1=已解锁(需断电重协商才使功率档生效)"

hr
echo "【旁路/停充】"

echo "  input_suspend = $(rd $QB/input_suspend)  ← 高通硬断充位：1=断开充电输入；PPS 重协商时短断 0.3 秒用它"

echo "  smart_chg     = $(rd $QB/smart_chg)  ← 小米停充掩码(本模块主用)：格式 0x{电量<<16 | 标志位}"

echo "  bp_on         = $(rd /data/adb/MiBypassCharge/bp_on)  ← 模块记账文件(非内核节点)：模块认为当前是否在旁路"
hr
