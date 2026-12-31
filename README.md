# 旁路供电守护（Redmi K70）

KernelSU 模块：插上充电器后，电池充到设定电量就停止充电，手机由适配器直供（电池 0 W）。
停充走小米充电驱动的官方位 `smart_chg` —— 和安全中心「导航断充保护」同一条路，
状态由驱动保持，拔插不丢，不需要周期性重写。

- 机型：**仅基于 Redmi K70**（`23113RKC6C` / `vermeer` / SM8550）**本机测试**，其他机型未验证，见下方[可能的兼容设备](#可能的兼容设备未测试)
- 系统：HyperOS 2（实测 `2.0.205.0.VNKCNXM`，Android 15）
- Root：**仅 KernelSU**（WebUI 依赖 `window.ksu`，不支持 Magisk / APatch）
- 模块 = root 脚本 + WebUI + **内置壳 App**（v1.9 起回归）：壳 App 提供 WebUI 入口、磁贴与（v1.9 的）常驻状态通知，不参与旁路裁决；
  安装模块时可用**音量上/下**选择装或不装（15 秒无操作默认装）；不选装仍能旁路，只是没有上述 App 功能。
  v2.0 起通知默认关闭（`NOTIFY=0`），壳 App 主要用于打开 WebUI 与磁贴总开关（日常使用推荐 1.9.2 版本）。
- 注：本人制作模块初衷为自用，可能因学业原因维护修理不及时，欢迎提 Issue，但无法保证响应时效。目前仅考虑针对本机开发。

## 目录

```
module/                    模块本体（可直接打包成 zip 刷入）
  META-INF/                KernelSU 安装脚本入口
  module.prop              模块信息
  customize.sh             安装时权限设置
  service.sh               开机一次性写入阈值（v2.0 起不留常驻进程；v1.9 为拉起看护与监听器）
  uninstall.sh             卸载时两步复位 smart_chg，保证不会留下"永远不充电"
  bin/bg-lib.sh            公共函数：内建 read 读电池、flock 写节点、smart_chg 掩码
  bin/bg-full-watch.sh     「本次充满」期间的拔电监听（事件驱动，拔电恢复 auto 后退出）
  bin/bg-ctl.sh            控制接口：status / full / auto / toggle / set / boot / stop / log
  webroot/                 WebUI 单页（HTML 内联 JS，无外链，避免 WebView 缓存旧代码）

docs/
  变更说明.md              从 v1.1 到 v2.1.0 的改动、实测数据、踩过的坑（含各版本根因分析）
  调试速查.md              命令速查、进程组归属自查（v1.8.1 的坑）、通知图标排查（v1.9.0）
  test.sh                  1.9 历史回归脚本（42 项；2.0 已删掉守护/隐藏 UI，不再适用）
  probe-k70.sh             节点探针（默认只读；--test 会逐项写并还原，供新机型用）
  evidence/                初版分析与历史证据：官方 smart_chg 机制结论、自写 AXML 解码器、
                           v1.1 失败审核报告（已过期，仅留档）
  screenshots/             README 引用的界面截图

build.sh                   打包：读 module.prop 的版本号，生成 MiBypassCharge-v<版本>.zip
```

## 构建 / 安装

```bash
bash build.sh                       # 生成 MiBypassCharge-v<版本>.zip
# KernelSU → 模块 → 从本地安装 → 选 zip → 重启
```

## 使用

进 KSU 模块卡片点「打开」进入 WebUI：

> **2.0 之后版本说明**：后台守护、插拔监听、状态通知已移除（对应设置项已从 WebUI 删除）。
> 模块只把设定阈值一次性写进 `smart_chg`，由驱动自己到点停充、按自带窄迟滞补电；
> 打开 App / WebUI 手动开关旁路，开机时如总开关为开则写一次阈值，平时不留常驻进程。
> 「本次充满」是临时单次操作：点击后临时拉起一个拔电事件监听，拔电即恢复阈值并退出。
> 壳 App 仍可打开 WebUI、磁贴可开关总开关，功能未改。
>
> **⚠️ 2.0 之后版本主要作者自用，兼容性可能下降**：停充只走 `smart_chg`，
> 不再回退 `night_charging` / `input_suspend`；未在 K70 以外的机型验证。
> **使用完整功能推荐 1.9.2 版本**（功能完整、有守护兜底），如果能接受去掉的部分功能可以考虑更新2.0之后版本。

| 控件 | 作用 | 版本 |
|---|---|---|
| 旁路供电（总开关） | 开：充到设定电量开启旁路；关：正常充电 | 全版本 |
| 充到多少开启（− 数字 +） | 插电后充到该电量就开启旁路，低于阈值由驱动自行补电；20–100%，±5 或直接输入（v1.8.4 前下限 40%） | 全版本 |
| 状态胶囊（顶部） | 点按 = 消除闪烁（重置停充位，修 90%+ 高电量 PPS 反复降档导致的灵动岛闪烁）；长按 = 快充提示电量宫格（默认 / 关闭 / 10–100%） | 2.1.0 起；之前版本仅作状态显示 |
| 本次充满（按钮） | 已插电时可点：清掉停充位、临时充到满；拔电后自动恢复设定阈值并退出监听；期间按钮变「恢复自动」，可随时点它取消并回到阈值 | 2.0 之后版本 |
| 启用公版 PPS（按钮） | 未插电时切换 `pd_verifed`，预置后插电使用公版 PPS；插电后锁定不可改 | 1.9.2 起 |
| 状态通知（常驻卡片） | 显示「旁路中/充电中 + 设定电量」，带「停止/开启」按钮，点通知打开 WebUI | 1.9.0–1.9.2（2.0 移除） |
| 控制中心磁贴 | 下拉磁贴显示旁路图标，点击切换，等效控制总开关；长按进 APP | 1.9 起 |
| 立即旁路（按钮） | 一键开旁路（`bg-ctl on`），无需等阈值 | 1.9.2 及以前（2.0 移除，改为「本次充满」） |
| 通知模式 / 插拔即时响应 / 巡检间隔 / 深睡计时修正（WebUI 设置） | 通知显示模式、logcat 插拔即时刷新、巡检间隔、深睡计时修正开关 | 1.8.4–1.9.2（2.0 移除） |

> **通知与「插拔即时响应」（v1.9.2 及以前）**：MIUI 会拦截发给 App 的系统 `POWER_CONNECTED` 广播，
> 通知的刷新只能靠两条路——「插拔即时响应」（logcat 事件，0.2%/天）或 daemon 巡检。
> 若关掉即时响应，快速拔插（短于一个巡检周期）daemon 感知不到变化，
> 可能会出现已开始旁路但通知没恢复等问题。开了通知就建议把「插拔即时响应」也打开。

**界面截图（以实际界面为准，图为1.9.2）**：

| WebUI 状态与控制 | WebUI 省电设置与日志 |
|---|---|
| <img src="docs/screenshots/webui-main.jpg" alt="WebUI 状态与控制" width="263"> | <img src="docs/screenshots/webui-settings.jpg" alt="WebUI 省电设置与日志" width="251"> |

## 更新日志

完整更新日志见 [docs/更新日志.md](docs/更新日志.md)。

## 可能的兼容设备（未测试）

`smart_chg` 是小米/红米部分机型存在的充电保护位，K70 外的机型可能也有同样的接口，**但是不一定可以稳定使用**。满足以下条件的设备**理论上可能可用，尝试可能存在风险**：

> 2.0 之后版本已不再回退 `night_charging` / `input_suspend`，只依赖 `smart_chg`，兼容范围比 1.9.x 更窄。
> **走兼容的设备需使用 1.9.2 版本**（限制是只在80%电量之上生效）。

- KernelSU v3.x（WebUI 依赖 `window.ksu`）
- 高通平台，`/sys/class/qcom-battery/smart_chg` 节点存在且可写
- `getprop persist.vendor.smartchg` 的值含 `bit1`（支持导航断充）
- HyperOS / MIUI 且系统里确实有「导航断充保护」功能

**已在其他机型上跑通的案例，以及对应的 HyperOS 版本，见
[酷安评论](https://www.coolapk.com/feed/75130364?s=YWVlNGFmNTYyMjg3NTUwZzZhZmZkYzAwega1673)。**
这些是用户自行测试的结果，不是作者验证的，仅供参考。

自检（root 终端）：

```sh
ls -l /sys/class/qcom-battery/smart_chg
getprop persist.vendor.smartchg        # 含 bit1 即支持
```

> **重要：作者本人只有一台 K70，没有其他任何设备可以测试。**
> 上述"可能兼容"只是基于接口存在性的推断，**不代表已验证，更不能保障安全**。
> 在其他机型上使用属于你自己的测试行为，请先读 `DISCLAIMER.md`，
> 并确认你会执行救急命令或恢复出厂设置。

## 注意

- **更新 WebUI 后界面没变化**：KernelSU 的 WebView 有缓存。光退出重进不够，
  需要 `am force-stop me.weishu.kernelsu` 并删掉
  `/data/data/me.weishu.kernelsu/app_webview` 再进。
- **卸载**：KernelSU 里移除模块即可，`uninstall.sh` 会走 `0x2 → 等 3 秒 → 0` 两步复位。
- 用 KernelSU「禁用」而不是「卸载」时，`uninstall.sh` 不会执行；驱动状态保持到重启。
- 只验证过 K70 / HyperOS 2。其他机型先用 `docs/probe-k70.sh`（只读模式）确认 `smart_chg`
  存在且 `persist.vendor.smartchg` 含 `bit1`。

## 免责声明

见 [DISCLAIMER.md](DISCLAIMER.md)。简要说：本项目修改系统充电行为，**可能导致设备无法充电或系统故障**，
请自行承担风险并保留救急手段；与小米、KernelSU 及任何厂商无关。

## 致谢

- [bypass-charger](https://github.com/QiZhi-yi/bypass-charger)（v10.3.5）——工程实践参考：
  `flock` 串行化写充电节点、KernelSU 禁用状态检测、退出时复位充电、`trap EXIT` 兜底；
  `night_charging` 停充位（1.9.2 用作兼容回退，2.0 已移除）也来自该项目。
- [FreePPS](https://gitee.com/Seyud/FreePPS)——公版 PPS 实现参考。

## 许可

GPL-3.0，见 [LICENSE](LICENSE)。
