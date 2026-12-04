# 旁路供电守护（Redmi K70）

KernelSU 模块：插上充电器后，电池充到设定电量就停止充电，手机由适配器直供（电池 0 W）。
停充走小米充电驱动的官方位 `smart_chg` —— 和安全中心「导航断充保护」同一条路，
状态由驱动保持，拔插不丢，不需要周期性重写。

- 机型：**仅基于 Redmi K70**（`23113RKC6C` / `vermeer` / SM8550）**本机测试**，其他机型未验证，见下方[可能的兼容设备](#可能的兼容设备未测试)
- 系统：HyperOS 2（实测 `2.0.205.0.VNKCNXM`，Android 15）
- Root：**仅 KernelSU**（WebUI 依赖 `window.ksu`，不支持 Magisk / APatch）
- 模块 = root 脚本 + WebUI + **内置壳 App**（v1.9 起回归）：壳 App 只负责常驻状态通知，不参与旁路裁决；
  安装模块时可用**音量上/下**选择装或不装（15 秒无操作默认装）；不选装则无通知功能，旁路本身不受影响
- 注：本人制作模块初衷为自用，可能因学业原因维护修理不及时，欢迎提 Issue，但无法保证响应时效。目前仅考虑针对本机开发。

## 目录

```
module/                    模块本体（可直接打包成 zip 刷入）
  META-INF/                KernelSU 安装脚本入口
  module.prop              模块信息
  customize.sh             安装时权限设置
  service.sh               开机拉起看护与监听器
  uninstall.sh             卸载时两步复位 smart_chg，保证不会留下"永远不充电"
  bin/bg-lib.sh            公共函数：内建 read 读电池、flock 写节点、smart_chg 掩码
  bin/bg-daemon.sh         守护主循环：自适应轮询、阈值滞回、退出复位
  bin/bg-supervise.sh      看护循环：守护退出就重启，活着时零唤醒
  bin/bg-watch.sh          插拔监听：logcat 跟电池事件，插拔时即时叫醒守护
  bin/bg-ctl.sh            控制接口：status / on / auto / toggle / set / boot / stop / log / restart
  webroot/                 WebUI 单页（HTML 内联 JS，无外链，避免 WebView 缓存旧代码）

docs/
  变更说明.md              从 v1.1 到 v1.9.0 的改动、实测数据、踩过的坑（含各版本根因分析）
  调试速查.md              命令速查、进程组归属自查（v1.8.1 的坑）、通知图标排查（v1.9.0）
  test.sh                  全量回归脚本（42 项，跑完自动还原配置）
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

| 控件 | 作用 |
|---|---|
| 旁路供电（总开关） | 开：充到设定电量开启旁路；关：正常充电 |
| 充到多少开启（− 数字 +） | 插电后充到该电量就开启旁路，低于它自动恢复；40–100%，±5 或直接输入 |
| 立即旁路（按钮） | 点一下立即旁路，再点一下恢复自动；停充/恢复由充电驱动执行，可能存在延迟 |
| 状态通知（开关） | 开=插电时常驻通知（需安装 App），可临时开关旁路。**如开启建议打开「插拔即时响应」，否则通知可能出现延迟**；关=不弹通知 |
| 通知模式（下拉） | 模式一：按钮临时取消/恢复自动旁路；模式二（默认）：按钮临时停止/开启旁路状态。关闭通知后不显示 |
| 插拔即时响应（开关） | 开=插拔立刻响应（多耗约 0.2%/天）；关=省电，等下次巡检 |
| 巡检间隔（− 数字 +） | 平时多久看一眼电量，5–120 秒，越小越灵敏越费电 |
| 深睡计时修正（开关） | 开：长睡核对墙钟，缓解睡眠把巡检间隔拉到过长（默认开） |

**界面截图**（两张宽度不同是为了显示等高）：

| WebUI 状态与控制 | WebUI 省电设置与日志 |
|---|---|
| <img src="docs/screenshots/webui-main.jpg" alt="WebUI 状态与控制" width="263"> | <img src="docs/screenshots/webui-settings.jpg" alt="WebUI 省电设置与日志" width="251"> |

> **通知与「插拔即时响应」**：MIUI 会拦截发给 App 的系统 `POWER_CONNECTED` 广播，
> 通知的刷新只能靠两条路——「插拔即时响应」（logcat 事件，0.2%/天）或 daemon 巡检。
> 若关掉即时响应，快速拔插（短于一个巡检周期）daemon 感知不到变化，
> 可能会出现已开始旁路但通知没恢复等问题。开了通知就建议把「插拔即时响应」也打开。


**状态通知**（v1.9 起，需安装内置壳 App）：常驻卡片显示「旁路中/充电中 + 设定电量」，带「停止/开启」按钮，临时切换不改变配置。
点通知可打开 WebUI。

旁路中：![旁路中通知](docs/screenshots/notification-on.jpg)

充电中：![充电中通知](docs/screenshots/notification-off.jpg)

**控制中心磁贴**（v1.9 起，需安装内置壳 App）：下拉磁贴显示旁路图标，点击切换，等效控制总开关；长按进 APP。

## 更新日志

### v1.9.1（2026-12-04）— 通知双模式与 UI 打磨（预发行）

- **通知双模式**（WebUI「通知模式」下拉，默认模式二）：
  - 模式一：插电总显示「自动旁路生效中」；点「关闭」→「自动旁路已关闭 / 本次取消旁路，下次插电恢复」，
    按钮只是临时取消，拔电自动恢复，不用等充到阈值才能关。
  - 模式二：按实际旁路位显示「旁路中/充电中」，按钮临时停止/开启旁路。
- **`Shell.State` 一次 su 多读 `.pause` 与 `NOTIFY_MODE`**（仍单次 su，无额外开销）；
  `bg-ctl set NOTIFY_MODE` 入白名单并立即唤醒 App 重画。
- **BOOTTIME 做成 WebUI 开关**（v1.8.4 的深睡计时修正，默认开）。
- **安装说明**补上"磁贴也依赖 App，不装则无通知、无磁贴"。
- **图标**：App 图标去掉圆角、`ic_launcher_round.xml` 删除；通知 smallIcon 直接用 `R.mipmap.ic_launcher`。
- **UI 措辞与样式**：通知模式移到通知下方、关通知后隐藏；下拉高光跟随蓝色、边线与数字框一致；
  多处文案按实测体验修正。

### v1.9.0（2026-12-03）— 状态通知回归 + 插拔即时刷新（预发行）

- **壳 App 与常驻状态通知回归**：模块重新内置壳 App，安装时可选，
  `service.sh` 首次开机自动安装并申请通知权限。通知常驻显示"旁路中/已停充"，带
  「停止/继续」按钮；WebUI 新增 `NOTIFY` 开关（`bg-ctl set NOTIFY 0/1` 立即撤/补）。
- **插拔即时刷新**：`write_bp` 状态变化 / 插拔时发现变化，都直接广播唤醒壳 App 重画，
  不再等 daemon 下一轮巡检；拔电走专用 `UNPLUG` 广播直接撤通知（避开读滞后的 sysfs 画出残留卡片）。
  `wake_app` 会先 `am kill` 被 MIUI Greezer 冻结的进程，但保护前台进程（`oom_score_adj<200` 不 kill），
  拔电后 `reap_app` 回收后台 App 进程。
- **`bg-ctl resume`**：解除本次退出、回到自动裁决（不进手动模式），供通知「继续」按钮用。
- **三个 ANR / 性能修复**：进程识别改用 `cat` 读 `cmdline`（`tr` 在 `/proc` 读不到时会转读 stdin 卡死吃满 CPU）；
  `pause` 的第二次清停充位改为脱离进程组异步执行（3.55 s → 0.08 s）；
  WebUI 总开关以 `status` 为准，磁贴改过后不再显示旧值。
- **壳 App 内部**：一次 su 读回全部状态（原三次合并为一次）；控制中心磁贴下拉时用缓存值，
  无缓存才起 su；权限精简到只剩 `POST_NOTIFICATIONS`（开机唤醒由 `service.sh` 兜底，删掉 `RECEIVE_BOOT_COMPLETED`）。
- **拔电回收 App**：拔电撤通知后杀掉后台壳 App 进程；前台不杀（避免闪退），
  并延迟 30 秒补查一次，退到后台就补杀。
- **修「没到电量就旁路」**：`do_on` 里 `smart_set` 成功但 `wait_stopped` 失败时，
  停充位已写进驱动却没回滚（日志 `do_on failed, backoff 6 ticks`），`smart_chg` 卡在非 0
  → 电量没到阈值就不充电。现在失败分支用 setsid 异步 `smart_clear` 回滚。
- **插电唤醒修复**：① App 侧 `plugged` 判定加 VBUS 电压兜底（与 daemon 的 `on_charger()` 一致），
  修掉「插电瞬间 `usb/online` 还没落 1 → App 误判未插电 → 撤通知且不补」；
  ② `wake_app` 加 mkdir 原子锁 + 3 秒去重，修掉 daemon 一轮内 ONCH 变化与 `write_bp`
  各调一次导致的并发 `am kill`/`broadcast` 互相打架（App 起不来、通知不出）；
  ③ `write_bp` 状态变化时用 `force` 跳过去重，否则「插电→BP ON」两次 CHECK 的第二次被吞，
  通知停在"旁路已关闭"不再更新。


### v1.8.4（2026-11-29）— 修充过阈值才停

- **快档窗口从阈值前 3 格扩到 10 格**（尝试缓解快充下过充问题）。窗口原来比"睡一次能涨的量"还窄：
  `CHECK_INTERVAL=120` 时一觉涨 3.8~5 格，整段窗口被跳过，于是冲到 84/86 才停。
- **新增 `BOOTTIME` 开关，默认开启**（尝试修复/缓解系统深睡导致的计时失效）：`sleep` 只计清醒时间，深睡时 120/240 秒会被拉长到十几分钟
  （实测出现过 383 秒、1885 秒）。开启后长睡按 1/4 切段，每段用 `/proc/uptime` 核对墙钟，到点立即结束。
  想退回旧行为：`bg-ctl set BOOTTIME 0`。
- **`REASSERT_TICKS` 2 → 1**：旁路被驱动抢回去时（实测电流可达 11.5 A），原来要等两轮（240 秒两拍＝8 分钟）才重写。
- 开机保护期 30 轮 → 5 轮。
- 本版**不含**调试打印，开发期用的 `bg-ctl debug` 只保留在 beta 包。

### v1.8.3（2026-11-26）— 清理死代码

功能无变化，只删不用的东西，装上后行为与 v1.8.2 一致。

- **删掉旧数据目录迁移**（`/data/adb/bypass_guard` → 新目录）。v1.8.0 改名至今早已完成迁移，
  这段只在"新配置不存在而旧目录还在"时才跑；旧目录已归档到 `Test/Archive-dataadb/`，代码留着只会误导。
  代价：从 v1.7.x 直接升到本版不再自动继承旧配置（会走默认 80/75）。
- **删掉通知链路**：`notify()` / `push_ui()` / `hide_ui()` / `NOTIFY` 配置键 / `bg-ctl hide` 子命令。
  这些是"壳 App"时代的残留，`NOTIFY` 从未在 WebUI 里暴露、默认 0，等于 9 处调用全是空转。
- **删掉状态落盘**：`save_state()` 每轮把状态写进 `state` 文件，而界面读的是 `bg-ctl status` 的实时值
  （旧注释里也写明了"本来就不依赖这个文件"）。少一次无谓的 flash 写。
- **删掉 `bg-ctl pause` 别名**（等价于 `on`，没人调用）与 6 条未使用的 CSS 规则
  （`.divider` / `.segs*` / `.slabel*` / `.btn.ghost*` / `.active`），CSS 减重约 9%。

### v1.8.2（2026-11-25）— 收敛 cgroup 自救的日志

- v1.8.1 装到真机后发现：WebUI 每 3 秒轮询一次 `status`，每次都会走 `cg_escape` 并写一行日志，
  开着 WebUI 时 `bypass.log` 会被这行刷掉（还多一次 flash 写）。现在 `cg_escape` 默认静默，
  只有真正拉起常驻链的 `bg-supervise` 传 `loud`，每次启动只留一行取证记录；失败仍无条件记录。
- 真机证据（v1.8.1 实测）：`cgroup escape ok pid=28269: /uid_10290/pid_19726 -> /`
  —— `uid_10290` 就是 KernelSU 管理器，WebUI 路径的推断得到坐实。

### v1.8.1（2026-11-25）— 修好「划掉 KernelSU 后守护消失」

- **根因**：从 WebUI（`ksu.exec`）拉起的进程继承 KernelSU 管理器的 **app 进程组 cgroup**
  （`/sys/fs/cgroup/uid_<管理器uid>/pid_<管理器pid>`）。用户划掉 / force-stop 管理器时，
  Android 对该目录写 `cgroup.kill`，整组 SIGKILL —— 与 PPid、`oom_score_adj`、SELinux
  上下文都无关，所以此前"所有抗杀指标拉满仍被杀"。
- **修法**：`cg_escape`（`bg-lib.sh`）：启动时若发现自己在 `/uid_*/pid_*` 进程组里，
  就把自己写进 cgroup v2 根组 `/`，后续 fork 的 supervise / daemon / watch 全部继承。
  v2 在这台机器上只挂进程组控制器（内存/CPU 在 v1），迁移不影响任何资源记账。
  开机由 `service.sh` 拉起的链路本来就在根组，此函数直接返回，行为不变。
- 实测：入口 shell 冒充 app 进程组 → `bg-ctl boot` → 链路落到 `/` → force-stop 该 app
  后 supervise / daemon 全部存活；不修则全部消失。
- 附带修正一个认知错误：能扛住"杀管理器"的不是"native 二进制"，而是"出生在 v2 根组"。
  AdGuardHome 的 `iptables.sh`（纯 shell）同样存活，因为它在 `/`。

### v1.8.0（2026-11-20）— 模块更名，需卸载重装

**⚠️ 模块 ID 从 `bypass_guard` 改为 `MiBypassCharge`。KernelSU 以 ID 识别模块，
旧版与本版会被视为两个独立模块，直接覆盖安装会导致两套守护同时运行。
升级必须先卸载旧模块 → 重启 → 安装新版 → 再重启。**
配置会自动迁移（`/data/adb/bypass_guard` → `/data/adb/MiBypassCharge`），阈值等设置不丢。
（**注**：这段迁移逻辑已在 v1.8.3 移除。从 v1.7.x 直升 v1.8.3 会走默认 80/75；要保留原阈值，
先装 v1.8.2 让它把配置搬过去，再升 v1.8.3。）

- **修好「关了开关还在后台占资源」**：`WATCH=0` 时若直接改配置再 boot，监听进程不会被
  清理，会持续唤醒耗电。现在 boot 按当前配置校正 watch 进程，`ENABLED=0` 分支改为彻底
  `stop_all`。实测关闭总开关后 daemon / supervise / watch 全部停止，残留进程 0 个。
- **修好关开关瞬间界面闪一帧**：配置回读存在"写入未落盘、读到旧值"的窗口，会在关停瞬间
  画出反向状态。新增用户意图值兜底，toast 改为等画面绘制完成后再弹。
- **数据目录随模块 ID 调整**，首次运行自动从旧目录迁移配置。
- **WebUI 顶部改为读取本机真实机型 / SoC**，不再硬编码 K70。
- 安装横幅去掉易错位的方框，版本号改为从 `module.prop` 动态读取；底部说明支持换行。
- 回归测试 42 项全过。

### v1.7.3（2026-11-18）

两个小修，基于 v1.7.2：

- **守护状态不再误报"未响应"**：开总开关后守护要几百 ms 才起来，旧版在这段窗口里
  直接显示橙色"未响应"。现在 12 秒宽限期内显示中性的"启动中…"。
- **自动自愈**：`ENABLED=1` 但连续约 9 秒查不到守护时，自动调 `bg-ctl boot` 补齐链路，
  20 秒内最多一次。以前 supervise 那一环断了要手动重启服务，现在不需要了。
- **去掉调整充电上限时的 toast**：数字框本身已即时更新，重复弹提示反而打断连续微调。

### v1.7.2（2026-11-18）— 热修复

四个真机反馈问题 + 一个排查中发现的隐藏 bug，全部修复并在 K70 实机验证（42 项回归全过）。

**1. 关掉总开关后彻底停进程，真正省电**
旧版 `ENABLED=0` 只是让守护低频空转，`daemon` / `supervise` / `watch` 三个进程一个没停。
现在关开关会按 `supervise → daemon → watch` 顺序全部终止（先停 supervise，否则它 3 秒后
把 daemon 拉活），零常驻、零唤醒；开机脚本也走同一入口，关闭态不启动任何进程。

**2. 去掉"手动充电"模式，修好回不到自动**
旧版点过手动后会写成 `MODE=force_off`，只有充满 100% 才回自动，实际卡死在手动两态。
手动充电本就等价于关掉总开关，没必要单列一个模式。现在按钮是**「立即旁路 ↔ 恢复自动」**
两态，切换只在 `force_on` 与 `auto` 之间；老配置里的 `force_off` 会自动迁移为 `auto`。

**3. 开关视觉真正跟手（修开关颜色不同步）**
现象：点开关后滑块滑到另一侧，但背景还是蓝色，要等几秒后 toast 弹出才变黑。
根因是两者走了不同的渲染管线——滑块位移 `transform` 在 GPU 合成层、不受阻塞；
背景 `background` 走主线程 paint，被 KernelSU 的同步 `exec` 冻结。现在背景改用
`.track::before` + `opacity` 过渡（同属合成层属性 + `will-change`），滑块与背景严格同步。

顺带把所有交互改成**乐观更新**：点下去先改视觉，命令异步跑，失败才回滚；校验完成后弹
系统 toast（`window.ksu.toast`）说明结果。

**4. 修"插拔即时响应"提示误闪**
刚打开该开关时监听器是异步启动的，旧逻辑在状态未刷新前就判成"启动失败"弹橙色警告、
几秒后又消失。现在加 8 秒启动宽限，期间显示中性的"启动中…"，确认超时仍未起来才提示失败；
总开关关闭时显示"已随总开关停止"、守护显示"已停止（省电）"而非"未响应"。

**5. 修插拔监听进程堆积（4 个实例）**
排查中发现 `bg-watch.sh` 会堆到 4 个实例，重复监听白费电。两处根因：① `logcat | while read`
fork 的子 shell 继承了 `EXIT` trap，退出时删掉了父进程仍持有的锁；② 启动函数主动删锁，
使去重失效。现在锁释放加 pid 校验、去重改为查进程表，反复开关/重复开机都稳定在 1 主 + 1 管道子。

详细根因分析与逐项测试结果见 [`docs/变更说明.md`](docs/变更说明.md) 的 §15–16 节。

### v1.7.1

修开关弹回、旁路中轮询没按间隔睡。详见 `docs/变更说明.md`。

## 可能的兼容设备（未测试）

`smart_chg` 是小米/红米部分机型存在的充电保护位，K70 外的机型可能也有同样的接口，**但是不一定可以稳定使用**。满足以下条件的设备**理论上可能可用，尝试可能存在风险**：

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
  手动救急：
  ```bash
  echo 0x2 > /sys/class/qcom-battery/smart_chg; sleep 4
  echo 0   > /sys/class/qcom-battery/smart_chg
  ```
- 用 KernelSU「禁用」而不是「卸载」时，`uninstall.sh` 不会执行；驱动状态保持到重启。
- 只验证过 K70 / HyperOS 2。其他机型先用 `docs/probe-k70.sh`（只读模式）确认 `smart_chg`
  存在且 `persist.vendor.smartchg` 含 `bit1`。

## 免责声明

见 [DISCLAIMER.md](DISCLAIMER.md)。简要说：本项目修改系统充电行为，**可能导致设备无法充电或系统故障**，
请自行承担风险并保留救急手段；与小米、KernelSU 及任何厂商无关。

## 致谢

部分工程实践参考了开源项目 [bypass-charger](https://github.com/QiZhi-yi/bypass-charger)
（v10.3.5），具体包括：用 `flock` 串行化写充电节点（它记录过并发写导致厂商充电驱动死锁的事故）、
KernelSU 禁用状态检测、退出时复位充电、`trap EXIT` 兜底。停充通道使用小米系统自带的
`smart_chg` 官方停充位，掩码语义见 `docs/变更说明.md` §10.1。

## 许可

GPL-3.0，见 [LICENSE](LICENSE)。
