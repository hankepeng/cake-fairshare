# cake-fairshare

> 一台 100M 的节点，1 人在线就给他 100M，5 人在线各 20M，10 人在线各 10M —— 自动跟随在线人数变化，不需要在面板里给任何人写死速度。

<p>
  <img alt="platform" src="https://img.shields.io/badge/platform-Debian%2012%20%7C%20Ubuntu%2022.04%2B-brightgreen">
  <img alt="kernel" src="https://img.shields.io/badge/kernel-4.19%2B-blue">
  <img alt="license" src="https://img.shields.io/badge/license-MIT-black">
</p>

基于 Linux 内核 CAKE 队列的 per-host 公平调度，把整机带宽按**当前在线客户端**平均分配。入口/出口双向整形，单人开几十条连接也抢不走别人那一份。

---

## 它解决什么问题

XrayR 这类后端在面板未设限时**不做任何带宽分配**，`SpeedLimit=0` 的连接上不挂限速器，数据包直接交给内核。此时谁抢到多少，取决于三件与"人"无关的事：

1. 内核 qdisc（Debian 内核默认 `pfifo_fast`，很多镜像改成 `fq_codel`/`fq`）
2. 每个客户端开了多少条 TCP 流
3. 各端的拥塞控制算法

结果是 **按流竞争，不是按人分配**。一台 100M 节点上 5 个人在线，实测常见分布是 `52 / 21 / 13 / 8 / 6`（开 16 线程下载的人拿一半），而不是每人 20。

在面板里给每个用户写死速度能解决"防抢占"，但解决不了"人少时浪费、人多时不够"——那需要一个会自己算的分配器。这就是本项目做的事。

## 效果对比

以 100M 节点、95mbit 整形为例：

| 在线人数 | 未整形（按流竞争） | cake-fairshare |
|:---:|---|---|
| 1 | 单流可跑满 100M | 95M 全给 |
| 2 | 各自单流约 50M；一方多线程则可能 80 : 20 | 各 ≈ 47M |
| 5 | 均值 20M，实测 6 ~ 52M，随谁在下载而变 | 各 ≈ 19M |
| 10 | 均值 10M，队列堆积，延迟从 20ms 涨到 200ms+ | 各 ≈ 9.5M，延迟基本不变 |

份额是**上限而非固定值**：3 人在线时每个人都能 burst 到 30M，空闲带宽不会被浪费。

## 原理

只有两件事，都作用在网卡上，与面板和账号体系无关：

```bash
# 出口：服务器 -> 客户端，按「目的 IP」公平（每个客户端一份）
tc qdisc replace dev eth0 root cake bandwidth 95mbit dual-dsthost

# 入口：客户端 -> 服务器，按「源 IP」公平（经 ifb 中转）
tc qdisc replace dev eth0 handle ffff: ingress
tc filter  add    dev eth0 parent ffff: protocol all u32 \
          match u32 0 0 action mirred egress redirect dev ifb0
tc qdisc replace dev ifb0 root cake bandwidth 95mbit dual-srchost
```

`final` 效果 = CAKE 的 deficit 整形器 + host 隔离：同一 IP 无论开多少流，总量不超过自己那一份；没人用满时自动释放给其他人。

## 快速开始

**一条命令**（安装 → 配置 → 启用 → 开机自启，全程无交互）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/hankepeng/cake-fairshare/main/install.sh)

> **国内服务器（GitHub 直连超时）用这条：**
>
> ```bash
> bash <(curl -fsSL https://gh-proxy.com/https://raw.githubusercontent.com/hankepeng/cake-fairshare/main/install.sh)
> ```
>
> 备用镜像：`ghfast.top`、`ghproxy.net`、`cdn.jsdelivr.net/gh/hankepeng/cake-fairshare@main`。
> 脚本内置多源自动回退，装完后的「在线升级」同样会自动走镜像，无需配代理。
> 自建镜像可用 `CAKE_DL_BASE=https://你的镜像/cake` 覆盖。


```

带参数时：

```bash
# 顺带停用机器上其它限速服务（批量部署时最省事）
bash <(curl -fsSL https://raw.githubusercontent.com/hankepeng/cake-fairshare/main/install.sh) --clean

# 指定带宽
bash <(curl -fsSL https://raw.githubusercontent.com/hankepeng/cake-fairshare/main/install.sh) 95mbit

# 只安装，不动配置
bash <(curl -fsSL https://raw.githubusercontent.com/hankepeng/cake-fairshare/main/install.sh) --no-init
```

已有配置的机器重复执行安装脚本时**不会覆盖配置**，只做 apply，可以放心当作升级命令用。

装完之后，**输入 `cake` 就能进菜单**（安装脚本会自动建这个短命令）：

```bash
cake
```

想让它自己判断该配成什么样，跑一条：

```bash
sudo cake optimize
```

它会分析机器、给出推荐、一次确认后把该配的都配好。细节见下面的「智能分析与一键优化」。

等价的拆开写法（已装好脚本时）：

```bash
sudo cake-fairshare init            # 默认参数
sudo cake-fairshare init --clean    # 默认参数 + 停用冲突服务
sudo cake-fairshare init 95mbit     # 指定带宽
```

`init` 会做四件事：生成配置、跑一次环境预检、立即启用整形、设置开机自启。

**带宽默认沿用机器上现有的整形速率**：如果这台机器之前已经用别的脚本限过速（比如 `bandwidth-limit.sh` 里写着 168/180），`init` 会读出来继续用，而不是套默认的 180——避免"装个工具结果速度变了"。想改就显式给值。

默认参数就是**为境外代理节点准备的**：

| 项 | 默认值 | 说明 |
|---|---|---|
| 网卡 | 默认路由那块 | 无需指定，多网卡机器才需要手选 |
| 带宽 | `180mbit` | 对应 200M 峰值套餐（90% 留余量） |
| 方向 | `both` | 上下行都整形 |
| 入口参数 | `ack-filter` | 压缩上行纯 ACK，跨国链路提升有效吞吐 |

其他套餐直接传参：

```bash
sudo cake-fairshare init 95mbit     # 100M 峰值套餐
sudo cake-fairshare init 28mbit     # 30M 峰值套餐
sudo cake-fairshare init 475mbit    # 500M 峰值套餐
```

想改**默认值本身**（比如你所有机器都是 100M），改脚本头部两行即可，之后 `init` 不带参数就是你的标准：

```bash
DEF_RATE="95mbit"
DEF_CAKE_OPTS_INGRESS="ack-filter"
```

需要更细的控制（指定网卡、只限下行、自定义 cake 参数）时再走交互菜单：

```bash
sudo cake-fairshare      # 1 自检 → 2 启用 → 6 自启
```

手动安装：

```bash
git clone https://github.com/hankepeng/cake-fairshare.git
cd cake-fairshare
sudo install -m 0755 cake-fairshare.sh /usr/local/sbin/cake-fairshare
sudo cake-fairshare init
```

## 智能分析与一键优化

不想研究参数就用这个。它会先把机器摸一遍，再把结论摆在面前：

```bash
cake-fairshare analyze     # 只分析，不改任何东西
cake-fairshare optimize    # 分析 + 一键应用
```

```
智能分析
------------------------------------------------------------
  节点      美国1 · Debian GNU/Linux 12 (bookworm)
  硬件      2 核 / 419MB 内存 / 无 swap
  网卡      ens5   172.17.41.114/18   EIP/NAT：出方向才是平台限速点
  整形      ● 运行中   出口 168 / 入口 180 Mbps
  测速      7 次，下行峰值 171.28 / 上行峰值 159.18 Mbps
  采样      39 条，出口峰值 26.5 Mbps，最大积压 4542 字节
  并发      8 个客户端 IP / 108 条连接
------------------------------------------------------------

  推荐      出口 168 / 入口 180 Mbps
  理由      沿用当前出口 168 / 入口 180 Mbps（已在限速，不自动改动这个数字）
  待补齐    每日日报
------------------------------------------------------------

将要执行
------------------------------------------------------------
  · 网卡      ens5
  · 带宽      出口 168 / 入口 180 Mbps
  · 每日日报  开启（每天 23:00）
```

`optimize` 一次做完这些事：清掉会抢根队列的旧限速 → 写配置 → 启用整形 → 装开机自启 → 开每分钟采样 → 开每日日报。缺哪项补哪项，已经有的跳过。

### 带宽推荐的安全边界

这是刻意设计得**保守**的：

| 机器状态 | 推荐取值 |
|---|---|
| 已在限速 | **沿用当前值，绝不自动改数字** |
| 新机器、残留别的限速脚本 | 沿用那个脚本的速率 |
| 新机器、有测速记录 | 测速出方向峰值的 95% |
| 新机器、什么都没有 | 默认 180mbit |

原因是踩过坑：测速记录里可能包含"临时关掉整形"测出来的值（实测见过 190M 的机器测出 415M），拿它 ×95% 会推荐到远超套餐上限的数值，一键点下去就可能被平台限速。所以：

- 已有整形时，`optimize` **只补齐缺的东西，不动带宽数字**
- 如果测速确实显示能力高于当前上限（1.02~2 倍区间），会额外问一句「是否同时上调到 X Mbps？」，**默认不动**
- 超过 2 倍则判定为"那次是关掉整形测的"，明确不采纳

## 交互菜单

```
  CAKE 公平带宽分配 v3.6.8   美国1 · Debian GNU/Linux 12 (bookworm)
------------------------------------------------------------
  状态：● 运行中      网卡 ens5   下行 168mbit / 上行 180mbit   方向 both
------------------------------------------------------------
  1) 环境自检（系统 / 内核 / 网卡 / qdisc / BBR / cake 支持）
  2) 一键优化 / 自定义配置（先分析再套用推荐值）
  3) 查看当前状态快照
  4) 实时监控（总体 / 按客户端看每个 IP 的带宽）
  5) 停止整形并恢复原始 qdisc
  6) 开机自启（安装 / 移除 / 查看）
  7) 只改带宽（不动网卡与方向）
  8) IPv6 与多 IP 用户说明（进阶）
  9) 高级：分方向微调 / cake 参数（一般不用动）
 10) 采样日志与现场诊断
 11) 带宽健康报告（是否被限速，可给小白看）
 12) 立即测速并记录（马上跑，不等空闲）
 13) 在线升级（检查并升级到 GitHub 最新版）
  0) 退出
------------------------------------------------------------
  建议 未开日报  → 选 2 一键补齐
```

**第 2 项是唯一的主入口**，其余各项都是查看或单项微调。菜单底部会自动列出"还缺什么"，缺项存在才显示。

- **启用前会打印将要执行的 tc 命令**，确认后才落地；执行失败会清理状态记录，不留半成品。
- 第 `4` 项每 2 秒刷新一次整机上下行实速与 qdisc 的 `backlog`/`overlimits`，压没压得住一眼看得出。
- 第 `9` 项可追加 cake 原生参数，最常用的是 `ack-filter`：跨国链路的上行有大量纯 ACK 小包，压掉它们等于免费抬高有效吞吐，且**不改变限速值**。

## 命令行

```bash
cake                           # 短命令，等价于不带参数的 cake-fairshare
cake-fairshare                  # 交互菜单
cake-fairshare apply            # 按配置启用（无交互，systemd 使用）
cake-fairshare stop             # 撤销整形，恢复启用前的 qdisc
cake-fairshare status           # 快照
cake-fairshare monitor [网卡]   # 实时监控（整机）
cake-fairshare clients [秒] [行数]  # 实时监控（按客户端，默认 2 秒 / 10 行）
cake-fairshare log              # 采样一次（供 timer 调用）
cake-fairshare report [N]       # 查看最近 N 条采样
cake-fairshare check            # 现场诊断：判断是自身占满还是链路问题
cake-fairshare preflight        # 只检查环境冲突，不做任何改动
cake-fairshare init [带宽] [--clean]   # 一键配置 + 启用 + 开机自启
cake-fairshare health           # 带宽健康报告（限速历史，给小白看的版本）
cake-fairshare upgrade           # 检查并升级到最新版（--check 只看不升）
cake-fairshare sync-units        # 把 systemd unit 同步到当前版本的模板
cake-fairshare uninstall         # 停止整形并彻底卸载（--keep-data 保留日志与测速历史）
```

## 卸载

```bash
sudo cake-fairshare uninstall                    # 交互确认
sudo cake-fairshare uninstall --yes              # 无交互（批量下线用）
sudo cake-fairshare uninstall --keep-data        # 保留日志与测速历史
```

会停服务与 4 个定时器、恢复启用前的 qdisc、删除本工具创建的 `ifb`、命令、配置与状态；默认连日志和测速历史一起删。**不会动**网卡 IP、路由、DNS、BBR/sysctl、防火墙，也不会卸载 `speedtest` 命令。菜单第 14 项是同一功能。

## 环境预检与自动清理

新机器上往往已经躺着别的限速脚本（`wondershaper`、各种一键 htb 脚本）。它们和 cake 抢同一个根队列，开机时谁后跑谁生效，出问题时极难归因。菜单第 2 项在启用前会先做一次预检：

```bash
cake-fairshare preflight    # 只检查，不改动任何东西
```

检查项：

- 根队列不是 cake（`htb`/`tbf`/`hfsc`/`netem`…）
- 残留的 `ifb` 设备挂着别的队列
- **已启用、且会执行 tc 命令的 systemd 服务**——注意 unit 文件本身通常不含 tc 命令，真正的命令在 `ExecStart` 指向的脚本里，所以预检会顺着 `ExecStart` 去 grep
- `/etc/rc.local` 与 root 的 crontab 里的 tc 命令

发现冲突时会问你一句，同意后自动 `systemctl disable --now` 对应服务、删掉残留 ifb，并把停用过的服务名记到 `/etc/cake-fairshare/disabled-units`，方便随时恢复：

```bash
systemctl enable --now <被停用的服务名>
```

## 按客户端实时监控

菜单第 4 项 → 2，或直接：

```bash
cake clients          # 默认 2 秒刷新
cake clients 1        # 1 秒刷新
cake clients 2 6      # 2 秒刷新，表格区固定 6 行
```

**表格区固定 10 行**。有流量的客户端按速率排在前面，连上但没流量的也列出来，标注「空载」，按连接数排在后面。行数不足补空行，超过 10 个折成一行「另有 N 个客户端未显示」。

这样下面的汇总三行永远停在同一位置，不会随着客户端数量增减上下跳。

```
客户端实时带宽  ens5   上限 下行 168 / 上行 180 Mbps   Ctrl-C 退出
------------------------------------------------------------
  客户端 IP            连接       下行       上行       合计  占份额
  --------------------  ----  ---------  ---------  ---------  -------
  203.0.113.21            6      12.33       0.00      12.33     15%
  203.0.113.22            5       0.39       0.51       0.89      1%
  203.0.113.23            9          -          -          -  空载
  203.0.113.24            8          -          -          -  空载
  203.0.113.25            5          -          -          -  空载
  （另外 5 行留空，表格固定 10 行）

  活跃客户端 2 个（有流量的）   合计 下行 12.72 / 上行 0.51 Mbps
  每人估算份额 84.0 Mbps（168 ÷ 2）   出口占用 8%
  另有 3 个客户端连着但没有流量（不占份额）
------------------------------------------------------------
  出口队列积压 0 B   入口积压 0 B   （长期为 0 = 没到上限）
```

| 字段 | 含义 |
|---|---|
| 下行 | 服务器**发给该客户端**的实时速率（`bytes_sent` 增量） |
| 上行 | 该客户端**发来**的实时速率（`bytes_received` 增量） |
| 占份额 | 拿到的流量 ÷ 它应得的份额。100% = 正好用满自己那份 |
| 每人估算份额 | 上限 ÷ 当前有流量的客户端数 |

「占份额」低于 100% 只说明链路没跑满，不代表被限速；接近或超过 100% 才是抢满。

界面是**就地覆盖刷新**（光标归位 + 整帧一次写出），不是每帧清屏重画，所以不会闪屏。

### 数据来源与开销

- 数据源是 `ss -Htni`，读内核里**每个 socket 已有的字节计数器**：不 hook 数据包、不加 netfilter 规则、不碰 conntrack。
- 只统计**本地端口是本机监听端口**的连接（排除 22），所以 XrayR 出站到目标站的连接不会被误算成客户端。
- 实测（美国1，78 条连接，2 核）：单次采集约 **8ms**；1 秒刷新连续跑 30 秒共耗 **0.49 秒 CPU**，约单核 1.6%（默认 2 秒刷新约 0.8%）。
- 运行前后 `tc qdisc` 与 `iptables` 规则零变化，纯只读。

> 想看整机速率（含队列计数）用菜单第 4 项 → 1，或 `cake monitor`。

## 采样日志与诊断

带宽跑不满时，最难的是判断"是自己占满了"还是"上游/平台限速"。菜单第 10 项装一个每分钟采样一次的 timer，把答案留成数据：

```bash
cake-fairshare          # 第 10 项 → 1 开启
cake-fairshare report   # 事后回看
cake-fairshare check    # 事发时现场判断
```

日志是 CSV，一行一分钟，末尾还记录**连接数最多的 3 个客户端 IP**（用于区分「少数人多设备」和「多人共用一个出口」）：

```
2026-11-04 15:13:50,1.12,2.73,368479,4,437943,119,203.0.113.26,34,203.0.113.24,16,203.0.113.22,10,0,0
    时间             下行  上行  出口超限 丢弃 入口超限 连接数  #1 IP  条数  ...   出口积压 入口积压
```

同一项记录只多耗 5ms（一次 `ss` 调用），不在数据转发路径上，对延迟与吞吐零影响。

菜单第 10 项还包含**每日 23:00 自动日报**（开关 / 立即生成 / 查看），报表追加到 `/var/log/cake-fairshare-daily.log`，一周后直接看这个文件就有趋势。

`check` 会做三件事：1 秒实测当前上下行、与整形上限对比算占用率、列出连接数最多的对端 IP，然后直接给结论——

| 占用率 | 结论 |
|---|---|
| ≥ 85% | 链路已饱和，测速偏低是自己在占用，正常 |
| 40~85% | 部分占用，看连接是否分散 |
| < 40% | 本机空闲却慢 → 问题在上游链路、跨境路由或平台限速 |

有了这条基线，下次再遇到"只有 1-3M"，先 `check` 一眼就能定性，不用靠回忆。

日志超过 30000 行会自动裁到 20000 行（约 20 天），不用配 logrotate。

## 带宽健康报告

被限速时最想知道的是"这是不是我自己的问题"。菜单第 11 项（或 `cake-fairshare health`）把两类数据拼成一份可以直接看懂的报告：

```bash
cake-fairshare health
```

```
  整形上限：下行 190 Mbps / 上行 190 Mbps
  采样样本：50 条（每分钟 1 条，约 50 分钟）
------------------------------------------------------------
  时段        样本 连接峰值 下行峰值 下行均值 上行均值
  11-04 05:00       48        9      215.8        8.4        6.6

  下行峰值：215.8 Mbps（2026-11-04 05:22:02）
  出口峰值占用：89%（215.8 / 242.0 Mbps）
  队列最大积压：出口 0 字节 / 入口 0 字节
  → 队列从未被填满：上限比实际需求宽，不会成为瓶颈
------------------------------------------------------------
  历史测速记录 （/root/speedtest_history   基准：下行 169.93 / 上行 159.96 Mbps）
    2026/11/03 17:51   下行    1.94   上行    2.96 Mbps     <- 上下行都异常偏低
    2026/11/03 18:46   下行  166.66   上行  158.56 Mbps
```

数据分四块：

- **逐小时用量 + 队列积压**：来自每分钟采样。`backlog` 是判断「这个上限设得对不对」的关键——长期 0 说明从未把队列填满，上限比实际需求宽；出现积压说明上限确实在起作用。
- **入口丢弃判读**：`tc` 的 dropped 里大部分是 ack-filter 主动丢掉的重复 ACK，不是用户数据。报告会把两者拆开，只按真实数据包算比例：<0.1% 标「正常」，0.1%~0.5% 标「轻微」，≥0.5% 标「异常」。
- **饱和告警**：连续 30 分钟以上出口或入口 ≥90% 时，报告会直接给出「建议分流或临时提高上限」，而不是只丢一个「峰值占用 99%」让人自己猜。
- **历史测速**：来自测速记录目录（默认 `/root/speedtest_history`，可用 `SPEEDTEST_DIR` 覆盖）。
  - 低于历史峰值 30% 的记录标黄；**新版会在记录时自动换 2 个备用测速点复核**，全部偏低才写 `judge=low-all`，复核恢复正常的记为 `judge=recovered`，不会再出现「测速点坏了、却报线路被限速」的误判（新加坡4 的 1.3 Mbps 就是这种假警报）。
  - 换点复核仍低时，再开 4 路并发直连下载一个大文件做第三方验证（默认 8 秒）：能跑到基准 25% 以上记 `judge=low-ookla`（蓝色，测速服务异常），直连也低才记 `judge=confirmed-low`（黄色，确认偏低）；测试文件拉不到则记 `judge=low-unverified`（灰色，无法复核），不计入异常。
  - `PROBE_URL` 可换测试文件。**境外机器**用默认的 CacheFly 即可；**国内机器**建议换成国内可达的镜像（实测广州机：清华 TUNA 125.9、北外 BFSU 126.3 Mbps）：
    ```
    PROBE_URL="https://mirrors.tuna.tsinghua.edu.cn/ubuntu-releases/24.04/ubuntu-24.04.3-live-server-amd64.iso"
    ```
    最稳的是自建：在自己的 COS/OSS 或任意一台机器上放一个 200 MB 文件，指向它，不受第三方限速影响。
  - 19:00~01:00 的偏低单独标成「高峰偏低（常见波动）」，不计入异常次数。
  - 测速记录少于 5 条时报告写「样本不足，暂不判定」，不会给空数据打勾。
- **本月流量估算**：按采样累加流量，给出已用、日均和月底预测。在配置里设 `QUOTA_GB=1024`（或套餐额度）后会显示占比并在预计超量时提醒。默认按「出+入合计」计；AWS Lightsail 这类只按服务器发出计费的机器，再加 `QUOTA_MODE="egress"`，否则会高估近一倍。
- 这几行**不是脚本凭空生成的**，需要有人真的跑测速（立即测一次，或自行打开自动测速）后才会更新。

### 测速：立即测 / 自动测

```bash
cake speedtest          # 立即测一次并记录（菜单第 12 项）
cake speedtest --auto   # 先等链路空闲再测（定时器用这个）
```

**立即测速**在主菜单里就有，第 12 项，选完就开始跑，约 30 秒出结果并写入历史。**首次运行若没装 speedtest，脚本会自动安装**：先试发行版官方源（Debian/Ubuntu 的 deb 源、RHEL 系的 rpm 源），源不可用时自动改用 Ookla 官方静态二进制装到 `/usr/local/bin`，不依赖系统仓库，Alpine 精简系统同样适用。

**自动测速默认关闭，安装阶段也不跑测速**（包括固定测速点）。原因是一次测速要真实跑流：900M 档机器单次约 **800 MB**，常驻跑会持续吃掉套餐流量。需要时在菜单第 10 项 → 9 手动打开；首次开启会先跑 3 次测速把固定测速点定下来，让后续数据可比。开启后的行为是：

| 项 | 行为 |
|---|---|
| 触发时间 | 每 **4 小时**一次（00 / 04 / 08 / 12 / 16 / 20 点） |
| 测速点失效 | 固定点被 Ookla 下架时自动重选并写回配置 |
| 固定点劣化 | 连续 2 次靠复核才达标就自动换点 |
| 空闲判定 | 出、入两个方向都低于上限的 15% 才开测 |
| 忙的时候 | 每 30 秒复查一次，**最多等 15 分钟**，仍忙就放弃本次 |
| 去重 | 同一小时内已有记录就跳过（防止手动重跑写重复数据） |
| 失败处理 | 自动重试一次 |

也就是说，到点用户多不会硬测。它会先等，等不到就放弃这一轮，4 小时后再试——**绝不跟用户抢带宽**。

等待过程是可见的（`journalctl -u cake-fairshare-speedtest`）：

```
  等链路空闲：出/入都低于上限的 15% 才开测，最多等 15 分钟，仍忙就放弃本次
    20:00:15  出 42.80 / 入 18.30 Mbps，仍有负载，30 秒后复查（已等 0 秒 / 上限 900 秒）
    20:00:48  出 61.20 / 入 25.40 Mbps，仍有负载，30 秒后复查（已等 33 秒 / 上限 900 秒）
  ! 等了 15 分钟链路一直不空闲（最近一次 出 58.10 / 入 22.70 Mbps），本次跳过，不跟用户抢带宽
```

每次消耗的流量跟带宽成正比（Ookla 测试时长固定，网速越快跑得越多），实测（按每天 6 次全跑满计算）：

| 整形上限 | 单次流量 | 每天 | 每月 |
|---|---|---|---|
| 26M | 约 29 MB | 0.2 GB | 约 5 GB |
| 160M | 约 157 MB | 0.9 GB | 约 28 GB |
| 180M | 约 200 MB | 1.2 GB | 约 36 GB |
| 900M | 约 810 MB | 4.8 GB | 约 142 GB |

所以默认关闭；要用「被限速」的证据时再打开，或只用菜单第 11 项的立即测速。

四个可调项（`/etc/cake-fairshare/config`）：

```bash
AUTO_TEST_IDLE_PCT="15"    # 空闲阈值（占上限百分比），0 = 永远算忙
AUTO_TEST_MAXWAIT="900"    # 最长等待秒数，上限 1500（别和下轮触发撞车）
AUTO_TEST_SERVER_ID=""     # 固定测速服务器 id；留空每次自动选最近的
QUOTA_GB=""                # 套餐月流量（GB），填写后健康报告会按占比提醒
QUOTA_MODE="both"          # both=出+入都算；egress=只算发出（Lightsail）
```

> **首次开启自动测速时固定一个测速点**：取最近的 3 个服务器各实测一次，选双向都稳的那个写入 `AUTO_TEST_SERVER_ID`。之所以要实测而不是直接选延迟最低的，是因为延迟最低不代表带宽足（香港的 GSL 就出现过晚高峰只有 1 Mbps）。安装阶段不跑测速。想换可在 `/etc/cake-fairshare/config` 里改 `AUTO_TEST_SERVER_ID`，`speedtest -L` 可查本机附近的服务器 id。
>
> **测速点会自己更新，不用手动维护**：Ookla 下架某个服务器后，原 id 会一直报 `NoServersException`。脚本会识别这类报错（而不是网络抖动），立即从当前列表重选一个、写回配置并当场重测；另一种情况是测速点还连得上但持续偏低，连续 2 次靠换点复核才达标，也会把固定点换成复核中最好的那个。日志里对应 `SPEEDTEST server-invalid` 与 `SPEEDTEST repin` 两行。

历史文件只留最近 **7 天**（按文件修改时间删除，另加条数上限兜底）。

> 采样日志同样只保留 7 天，健康报告也只统计这个窗口。为了让「本月流量」不随裁剪变少，本月用量另存在 `/var/lib/cake-fairshare/traffic`（每分钟累加，跨月自动归零）。

最后一行是白话结论，不用自己解读数据。

> **采样看不出上游限速。** 被云厂商网关丢掉的包，系统里根本看不到，所以不存在"有连接但速度低 = 被限速"这种可靠判据（早期版本这么判过，实测 307 条连接 / 26 Mbps 就误报了）。判断有没有被限速，只能看历史测速记录。

## 在线升级

```bash
cake upgrade            # 检查 → 确认 → 升级，一步到位
cake upgrade --check    # 只看有没有新版，不动任何东西
```

菜单第 13 项等价。输出长这样：

```
在线升级
------------------------------------------------------------
  当前版本  3.4.1
  升级源    hankepeng/cake-fairshare
  正在检查  3.5.0
------------------------------------------------------------
  可升级：3.4.1 → 3.5.0
  现在升级？[Y/n]:
```

升级过程做了这些保护：

| 步骤 | 说明 |
|---|---|
| 下载 | 先走 GitHub API（raw 的 CDN 有缓存，刚发版可能拿到上一版），失败退回 raw，都失败给出手动命令 |
| 语法检查 | `bash -n` 不通过就放弃，绝不把半截文件装上去 |
| 备份 | 旧版存成 `/usr/local/sbin/cake-fairshare.bak.<旧版本>`，只保留最近 3 个 |
| 写入校验 | 落地后再读一次版本号，对不上自动回滚 |
| 同步 unit | 调用 `sync-units`，只补 unit 里缺的关键行（比如 speedtest 的 `Environment=HOME=`），不会无谓重启服务 |
| 重新应用 | 用**新**二进制跑一次 `apply`，带宽配置不变 |

回退很简单，备份文件名带版本号：

```bash
sudo install -m 0755 /usr/local/sbin/cake-fairshare.bak.3.4.1 /usr/local/sbin/cake-fairshare
```

> 改了仓库地址（fork、自建镜像）就改脚本顶部两行：
> ```bash
> UPGRADE_REPO="你的用户名/cake-fairshare"
> UPGRADE_BASE="https://raw.githubusercontent.com/你的用户名/cake-fairshare/main"
> ```
> 也可以用环境变量临时覆盖。

**连不上 GitHub** 会明确提示并给出手动命令，不会卡住或留下半成品。脚本化调用请用 `cake upgrade --yes`（非交互环境下不带 `--yes` 会拒绝自动升级）。

## 文件位置

| 路径 | 用途 |
|---|---|
| `/usr/local/sbin/cake-fairshare` | 程序本体 |
| `/usr/local/sbin/cake` | 指向程序本体的软链接，输入 `cake` 即可进菜单 |
| `/etc/cake-fairshare/config` | 网卡 / 带宽 / 方向 / 高级参数 |
| `/etc/cake-fairshare/state.<网卡>` | 启用前的 qdisc 与 ifb 名，用于精确回滚 |
| `/etc/systemd/system/cake-fairshare.service` | 开机自启单元（菜单第 6 项生成） |
| `/etc/systemd/system/cake-fairshare-log.{service,timer}` | 采样定时器（菜单第 10 项生成） |
| `/var/log/cake-fairshare.log` | apply / stop / 失败原因 |
| `/var/log/cake-fairshare-sample.log` | 每分钟采样 CSV |
| `/var/lib/cake-fairshare/last` | 上次采样的计数器基线 |

配置文件各字段：

```bash
NODE_NAME="新加坡1"        # 节点名称，显示在菜单/status/health/日报里
IFACES="eth0"              # 网卡，多块用空格分隔
RATE="160mbit"             # 基准带宽，上下行都用它
MODE="both"                # both = 双向整形；down = 只整形出口
RATE_EGRESS=""             # 留空跟随 RATE；填写则单独覆盖出口
RATE_INGRESS=""            # 留空跟随 RATE；填写则单独覆盖入口
CAKE_OPTS=""               # 追加到两个方向的 cake 参数，如 "rtt 70ms overhead 38"
CAKE_OPTS_INGRESS=""       # 只追加到入口，如 "ack-filter"
```

改完执行 `sudo cake-fairshare apply` 生效，或直接用菜单第 9 项改。

### 基准带宽 vs 单独设置：哪个生效？

三个字段的优先级很简单：**单独的出口/入口值一旦填了，就完全压过 `RATE`。**

```
RATE="168mbit"        ← 基准值，只在下面两项留空时使用
RATE_EGRESS="168mbit" ← 填了就用它，RATE 被忽略
RATE_INGRESS="180mbit"← 填了就用它，RATE 被忽略
```

对应到菜单：

| 菜单项 | 改的是什么 | 什么时候用 |
|---|---|---|
| 第 2 项「启用或重新配置整形」 | 网卡 / **基准**带宽 / 方向 | 首次启用、换网卡、想一把重配 |
| 第 7 项「调整带宽」 | 只改**基准**带宽 | 链路上下行对称、一处改全生效 |
| 第 9 项「高级参数」 | **单独的**出口/入口带宽 + cake 参数 | 上下行不对称（如 168/180）、加 `ack-filter` |

**坑在这里**：如果第 9 项已经填了 `RATE_EGRESS` / `RATE_INGRESS`，此时在第 2 项或第 7 项改「总带宽」是**不生效的**——单独值优先。

v2.9.1 起，这两处都会明确告诉你当前实际生效值，并询问是否清空单独设置：

```
  ! 这台机器在第 9 项单独设置过带宽：出口 168mbit / 入口 180mbit
    单独设置优先，所以本次填的"总带宽 168mbit"不会生效。
  是否清空单独设置，统一用 168mbit ？[y/N]:
```

想回到"一处改全生效"的简单状态：第 9 项里把出口/入口两项都填 `-` 清空即可。

**关于 `ack-filter`**：它只压缩 TCP 的纯 ACK 包，不改变整形带宽，适合客户端与节点之间有较大 RTT 的场景（例如国内连境外节点）。上行方向收益最明显，所以一般放在 `CAKE_OPTS_INGRESS`。若链路上有异常或需要排查丢包，先把它去掉再测。

## 回滚

```bash
sudo cake-fairshare     # 第 6 项 → 2 移除自启；第 5 项 → 停止整形
rm -rf /etc/cake-fairshare
```

`stop` 不是简单粗暴地删根队列，而是按 state 文件把你**启用前的那个 qdisc 挂回去**——原本跑 `fq` 的机器会精确回到 `fq`。

## 常见问题

**带宽应该填多少？** 实测值的 95% 左右。填满甚至超过实际链路时，队列不成为瓶颈，整形形同虚设。

**已经开了 BBR + fq，会冲突吗？** 不会。BBR 决定发多快，CAKE 决定怎么排队，两者不同层。内核 4.13 起 BBR 可自行 pacing，把 root qdisc 从 `fq` 换成 `cake` 不影响 BBR 工作。建议保留 `net.core.default_qdisc=fq` 作为兜底（tc 规则没生效时会回落，比 `pfifo_fast` 好）。

**同时有 IPv4 和 IPv6 呢？** tc 工作在 IP 层之下，v4/v6 共用同一个 qdisc，一定生效。但公平单位是 IP 而不是账号：一个用户双栈同时连接会被算成两个 host，拿两份份额。菜单第 8 项给了按前缀归并的方案。

**看到 `mq` 就以为挂不上？** 多队列网卡（virtio 常见）的根队列通常是 `mq`，但 `tc qdisc replace dev eth0 root cake` **是允许的**，它会整体替换掉 mq 及其叶子队列。只有在极老的内核上被拒时，才需要 `ethtool -L eth0 combined 1`（先 `ethtool -l eth0` 记下原值以便回滚）。

**和面板限速是什么关系？** 不冲突，串联后取较小值：`实际速度 = min(套餐档位, 总带宽 / 在线人数)`。CAKE 负责兜底公平，面板限速负责区分套餐。

**真的生效了吗？**

```bash
tc -s qdisc show dev eth0     # 应出现 cake ... bandwidth 95Mbit dual-dsthost
tc -s qdisc show dev ifb0
# overlimits / drops 持续增长 = 正在压制；backlog 长期堆满 = 带宽设高了
```

## 兼容性

| 系统 | 说明 |
|---|---|
| Debian 12 / Ubuntu 22.04+ | 内核自带 `sch_cake`，开箱可用 |
| Debian 11 / Ubuntu 20.04 | 内核 ≥ 4.19 同样支持（CAKE 自 4.19 进入上游） |
| RHEL / Rocky / Alma 9 | 需 `dnf install iproute iproute-tc`，`sch_cake` 在 `kernel-modules` 中 |
| 高于 2 Gbps | 单队列 CAKE 受 qdisc 锁限制，建议改用 `fq_codel` + 应用层限速，或等待 `cake_mq` |

## License

[MIT](LICENSE)

---

<details>
<summary>English</summary>

**cake-fairshare** shares a node's total bandwidth equally among currently online clients, using Linux `tc` CAKE queueing with per-host isolation — no panel-side per-user speed limits required. On a 100 Mbit node: 1 client gets ~100 Mbit, 5 clients get ~20 Mbit each, and a single client with 50 concurrent flows still cannot take more than its share.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/hankepeng/cake-fairshare/main/install.sh)
sudo cake-fairshare
```

Requires Linux ≥ 4.19 with `sch_cake` (Debian 12 / Ubuntu 22.04+ ship it). MIT licensed.
</details>
