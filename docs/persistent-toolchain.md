# 云端 VM 重置后工具链持久化（免 apt 重装）

适用场景：Muse 的云端 Linux VM 会周期性重置，`apt install` 装的
freerdp2-x11 / xdotool / imagemagick / xclip / pulseaudio 每次被清空；
apt 源又慢（实测 8–16 kB/s）甚至有死镜像卡死 `apt-get update`，
重装一次 10–20 分钟，远程桌面/微信连接跟着断数小时。
家目录（`~/`、`~/workspace`）跨重置持久，把工具链装到持久目录即可绕开。

实测环境：Ubuntu 24.04 x86_64，2026-12-30。

## 方案：conda 环境 + .deb 解压前缀（混合）

持久目录示例 `~/workspace/wechat-tools/`，总占用约 652 MB。

### 1. micromamba + conda-forge 装大部分工具

```bash
mkdir -p ~/workspace/wechat-tools/bin
cd ~/workspace/wechat-tools
curl -Ls https://micro.mamba.pm/api/micromamba/linux-64/latest | tar -xj bin/micromamba
export MAMBA_ROOT_PREFIX=$PWD/mamba-root
./bin/micromamba create -y -p $PWD/env -c conda-forge \
  xdotool xclip imagemagick pulseaudio
./bin/micromamba clean -a -y
```

实测：建环境 85 秒，环境 627 MB。得到 xdotool、xclip、
imagemagick（`import`/`magick`）、pulseaudio/pactl/paplay
（自带 `env/etc/pulse/default.pa`，守护进程可直接启动）。

两个坑（实测确认）：

- conda-forge 的 `freerdp` 包只有库（libfreerdp3），**没有 xfreerdp 客户端二进制**。
- conda-forge **没有 Xvfb**（只有 xvfbwrapper）。好在基础镜像通常自带 Xvfb；
  先 `command -v Xvfb` 确认，没有再想办法。

### 2. xfreerdp：下载 .deb 解压到持久前缀，不 apt install

freerdp2-x11 依赖闭包 98 个包，其中绝大部分基础镜像已有；
实测缺的只有 12 个，核心 4 个（其余是字体等非功能必需）：

```bash
mkdir -p ~/workspace/wechat-tools/debs ~/workspace/wechat-tools/freerdp-prefix
cd ~/workspace/wechat-tools/debs
apt-get download freerdp2-x11 libfreerdp-client2-2t64 libfreerdp2-2t64 libwinpr2-2t64
for d in *.deb; do dpkg-deb -x "$d" ../freerdp-prefix; done
```

约 1.2 MB 下载、解压后 4.3 MB。`apt-get download` 不需要 dpkg 锁，
不真正安装。版本随发行版而变：先用
`apt-cache depends --recurse --no-recommends freerdp2-x11` 算闭包，
再逐个 `dpkg -s` 找出基础镜像缺的包，只下缺的核心库。
cliprdr/rdpdr/rdpsnd/drdynvc 通道内置于 libfreerdp-client2，无需插件目录。

### 3. 入口脚本 env.sh

```bash
# ~/workspace/wechat-tools/env.sh
export WECHAT_TOOLS="$HOME/workspace/wechat-tools"
export PATH="$WECHAT_TOOLS/env/bin:$WECHAT_TOOLS/freerdp-prefix/usr/bin:$PATH"
export LD_LIBRARY_PATH="$WECHAT_TOOLS/freerdp-prefix/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
```

恢复脚本开头加一行 `source ~/workspace/wechat-tools/env.sh`，
原有 apt 安装块保留作兜底（持久工具也缺时才触发）。

## 实测结果

- 各二进制 `--version` 正常：xdotool / xclip / import /
  pulseaudio / paplay / pactl / xfreerdp 2.11.5。
- 测试显示器上：xdotool 读几何、xclip 剪贴板往返、import 截图均正常。
- conda pulseaudio：守护进程启动、加载 null-sink、设默认 source 均成功。
- xfreerdp 解压版：`ldd` 无 missing，带 DISPLAY `--version` 正常。
- 模拟重置冷启动（最小 PATH、只 source env.sh）：8 个工具全部就位，
  Xvfb + Pulse + xdotool + xclip + import + xfreerdp 全流程 3.3 秒。
  对比 apt 重装 10–20 分钟。

## 未验证 / 局限（如实说明）

- 真实 RDP 连接（clipboard/drive/microphone/sound 通道实际工作）
  在写本文时尚未用解压版 xfreerdp 实测，只验证了二进制、依赖与通道内置；
  首次正式采用请盯一轮完整连接和语音。
- xfreerdp 解压版依赖基础镜像已有的库；镜像大改版（换发行版版本）后
  需重新 `apt-get download` 对应版本 .deb 并重解压。
- 字体包未装，xfreerdp 界面字体走系统 fallback，理论不影响功能，未实测。
- conda pulseaudio 与系统 libpulse 客户端跨版本兼容未实测，
  需首轮验证语音通道。
- 本方案只消掉「重装工具」这一段；VM 重置本身、转发进程丢失、
  宿主机/虚拟机关机导致的断连不在范围内。
