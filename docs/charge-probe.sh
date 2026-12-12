#!/system/bin/sh
# charge-probe.sh — 充电状态一次性探针（只读，不写任何节点）
# 用法：MT 管理器里直接执行，或 su -c 'sh /sdcard/Download/ksu/probe.sh'

# 自提权：MT 管理器等普通 shell 读不到 sysfs，自动转 su 重跑
[ "$(id -u)" = "0" ] || { exec su -c "sh $0" 2>/dev/null; }

QB=/sys/class/qcom-battery
rd() { cat "$1" 2>/dev/null | tr -d '\n'; }
hr() { echo "--------------------------------"; }

# item <名称> <值> <说明>：值一行、说明缩进一行，避免窄终端里挤成一团
item() {
  printf '  %-13s = %s\n' "$1" "$2"
  printf '                    ↳ %s\n' "$3"
}

hr
echo "充电探针  $(date '+%m-%d %H:%M:%S')"
hr
echo "【充电器协议节点】"

item real_type "$(rd $QB/real_type)" "协商协议: PD_PPS/QC/Unknown"

item apdo_max "$(rd $QB/apdo_max)" "PPS 功率上限(W), 拔电默认 33"

item power_max "$(rd $QB/power_max)" "系统功率档(W), 灵动岛显示这个"

item adapter_svid "$(rd $QB/adapter_svid)" "充电器 VID, 2717=小米"

item adapter_id "$(rd $QB/adapter_id)" "充电器产品 ID"

item pd_verifed "$(rd $QB/pd_verifed)" "公版PPS标志, 1=已解锁"

hr
echo "【旁路/停充】"

item input_suspend "$(rd $QB/input_suspend)" "高通硬断充位, 1=断开充电输入"

item smart_chg "$(rd $QB/smart_chg)" "小米停充掩码(本模块主用)"

item bp_on "$(rd /data/adb/MiBypassCharge/bp_on)" "模块记账文件(非内核节点)"

hr
