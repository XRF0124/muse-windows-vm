# MuseWindowsVM

## 可直接复制的提示词

发给 AI 助手的一句话部署提示词（先把占位符换成实际 GitHub 仓库链接）：

```text
请按仓库 <GitHub 仓库链接> 的 README，在我的 Intel CPU + NVIDIA 显卡 Windows 电脑上部署通用 Muse Windows VM：复制 config.example.ps1 为 config.local.ps1，先让我确认 CPU、内存、存储和 GPU 配额，再启用 Hyper-V、创建虚拟机、配置 GPU-PV、控制面板和 Tailscale + RDP；不要安装任何第三方应用软件，不要替我登录任何账号，不要上传本地磁盘或敏感文件，不要把 3389 映射公网；任何重启、关机、注销动作执行前都必须先停下来征求我的明确同意，我不同意就不执行，Hyper-V 需要重启时只提示我自己操作；部署完成后列出实测结果和未测项目，并把仓库外真实 Muse 连接话术完整发给我，密码单独一行。
```

部署完成后发给 Muse 的一句话连接提示词（真实值只填在仓库外，公开仓库保留占位符）：

```text
我给你分了一台本地 Windows 虚拟机，仓库是 <GitHub 仓库链接>，虚拟机 Tailscale 地址是 <100.x.x.x>，Windows 用户名是 <muse>，密码为空（登录时直接回车），你先打开仓库读 docs/muse-setup.md，按手册把远程这一套一次配好：接 Tailscale 进同一个私有网络、远程桌面连进来截图实测能看屏幕点鼠标打字、配好新消息检测和断线自动重连，只操作这台虚拟机不碰我的主桌面，涉及登录扫码验证码付款停下来叫我，配完向我汇报结果。
```

Muse 的完整配置手册原文见 [docs/muse-setup.md](docs/muse-setup.md)。版本迭代和已修复问题见 [CHANGELOG.md](CHANGELOG.md)。

在支持的 Windows 主机上自动重建一台通用 Windows 11 Hyper-V 虚拟机，供 Muse 通过 **Tailscale + 远程桌面**使用。

项目只做两件事：**把 Windows 11 虚拟机建好**，以及**让你通过 Tailscale + 远程桌面连上它**。创建、资源配置、NVIDIA GPU-PV、控制面板都只为这两个目的服务。不安装任何第三方应用软件，也不附带任何软件安装包；虚拟机建好后，使用者自行安装需要的软件并登录自己的账号。

## 不包含的内容

- 不附带 Windows ISO、虚拟机硬盘、NVIDIA 驱动包或任何软件安装包。
- 不安装任何第三方应用软件。
- 不包含账号、密码、真实 IP、远程连接文件、登录状态、聊天记录、截图和个人文件。

## 当前硬件边界

当前版本只验证 **Intel CPU + NVIDIA GPU-PV + Windows Hyper-V** 路线：

- Intel CPU，支持且已启用硬件虚拟化。
- NVIDIA 显卡及支持 GPU-PV 的驱动。
- Windows 11 专业版或更高版本主机，建议使用 Windows 11 专业版客户机。
- 建议主机至少 24GB 内存；默认虚拟机 16GB 时推荐 32GB 或以上。
- 不保证 AMD CPU，不适配 AMD 显卡。检测到 AMD 显卡或 GPU-PV 不可用时会明确停止。

详见 [硬件要求](docs/硬件要求.md)。

## 默认配置

| 项目 | 默认值 | 说明 |
|---|---:|---|
| CPU | 主机逻辑处理器的 50% | 也可用 `CpuCount` 指定固定数量，不写死 12 核 |
| 内存 | 16GB | 固定内存，不使用动态内存 |
| 存储 | 80GB | 动态扩展 VHDX，路径可配置 |
| NVIDIA GPU-PV | 60% | 可改为 0–100%；0 表示不分配 |
| 账户 | Blank 保持空密码 | 不擅自改成随机密码；自动登录，RDP/PowerShell Direct 可用空密码（仅限私有 NAT/Tailscale）；显式填写 `$GuestPassword` 才会设置密码 |
| Tailscale | 官方 AMD64 MSI | 校验签名、长度和 SHA256；登录由使用者完成 |
| 私有网络 | `/24` NAT | 主机默认 `.1`、客户机默认 `.10`；无 DHCP，必须配置静态地址 |

## 安装

1. 从微软官方下载 Windows 11 ISO，不要使用第三方改版镜像：
   <https://www.microsoft.com/zh-cn/software-download/windows11>
2. 用管理员身份打开 Windows PowerShell，进入本项目目录。
3. 创建本地配置并修改 ISO 路径、存储路径和资源：

```powershell
Copy-Item .\config.example.ps1 .\config.local.ps1
notepad .\config.local.ps1
```

4. 检查配置并开始：

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\install.ps1
```

先做只读预检（不创建、不启动虚拟机）：

```powershell
.\install.ps1 -ValidateOnly
```

### Windows 安装路线

**路线 A：Unattend 无人值守（默认）** 需要微软官方 Windows ADK 中的 **Deployment Tools / oscdimg.exe**，用于把 Autounattend.xml 重打包进可启动 ISO。未安装时，预检会在创建虚拟机之前明确停止并给出微软 ADK 下载入口，不会卡在半路。部署 AI 可在使用者同意后安装微软官方 ADK 部署工具，不使用来源不明的 oscdimg。首次 Blank 模式保持 `$GuestPassword=''`，主流程会保持空密码并同步自动登录，不会擅自改成随机强密码。

**路线 B：Manual 手动安装（不安装 ADK）** 必须在 `config.local.ps1` 中同时设置：

```powershell
$WindowsInstallMode = 'Manual'
$GuestAccountMode = 'Manual'
$EnableAutoLogon = $false
```

先执行 `.\install.ps1 -NoStart` 创建虚拟机；得到使用者明确的开机许可后再启动，由使用者完成 Windows OOBE 并创建与 `$GuestUserName` 同名的账户。随后在使用者本机通过 `Get-Credential` 输入凭据，再执行 `.\install.ps1 -Stage Configure -GuestCredential $credential`。Manual 模式不会重置 OOBE 密码，也不会把密码写入 `deployment-state.json`；`muse-credentials.txt` 会明确写“密码由使用者自行保管”。没有保存凭据时，`-Stage TailscaleLink` 和 `-Stage ResumeAfterTailscale` 也要求传入 `-GuestCredential`。不要改回 Blank 假装账户已存在。Manual 路线不保存 OOBE 密码，也不会自动开启自动登录。

主流程依次完成：Hyper-V 检查、创建虚拟机、编译控制面板并验收桌面“虚拟机”入口、配置客户机静态 NAT/RDP、安装 Tailscale MSI、生成仓库外私人报告。已有虚拟机可运行 `.\install.ps1 -Stage Configure`；只验收控制面板可运行 `-Stage Controller`。

- Hyper-V 按需启用时始终使用 `-NoRestart`。需要重启时只提示使用者自行操作，脚本不重启、断电或注销主机。
- Unattend 会把 `autounattend.xml` 注入本地复制的官方安装介质根目录，再用微软 ADK 的 `oscdimg.exe` 重打包；ADK 与 Manual 的完整选择步骤见上节。
- 创建前和真正 `Start-VM` 前都会检查当前可用内存与其他运行中虚拟机的占用；不足时提前报告，不硬启动。
- 默认 Blank 仅用于首次无人值守。客户机就绪后，主流程保持空密码并同步自动登录，不会擅自改成随机强密码；如配置中显式填写 `$GuestPassword`，才把密码写入仓库外的私人凭据文件。
- 所有中文 PowerShell 脚本统一使用 **UTF-8 BOM**，避免 PowerShell 5.1 按本地代码页误读中文。

## 配置说明

集中修改 `config.local.ps1`，模板是 `config.example.ps1`。`config.local.ps1` 已被 `.gitignore` 排除。

- `CpuPercent = 50`、`CpuCount = 0`：按主机线程百分比计算；`CpuCount > 0` 时优先使用固定数量。
- `MemoryGB = 16`：默认给主机至少保留 4GB，可在配置中调整保留量。
- `StorageGB = 80`：仅创建时决定初始容量；已有虚拟机只能安全扩容，不能自动缩小。
- `VmStoragePath`：仅创建时决定存储位置，不会自动搬移已有虚拟机。
- `GpuPercent = 60`：VRAM 按 `TotalVRAM × 百分比` 计算，单位是**字节**；Compute/Encode/Decode 才使用十亿分比。设置后回读校验。
- `NatPrefix`、`HostNatAddress`、`GuestIpAddress`、`GuestDnsServers`：私有 `/24` NAT 和静态客户机网络；Internal NAT 不提供 DHCP。
- `DeploymentReportPath`：必须是仓库外绝对路径，真实地址、密码和 Muse 话术只写到这里。
- `GuestAccountMode = 'Blank'`：默认用于首次无人值守；主流程保持空密码，不会改成随机强密码。
- `GuestAccountMode = 'Manual'`：使用者在 OOBE 自行创建账户；已有虚拟机通过 `Get-Credential` 只读入内存。脚本不重置 OOBE 密码、不把密码写入 `deployment-state.json`，后续 `TailscaleLink` / `ResumeAfterTailscale` 需要显式传入 `-GuestCredential`。
- `EnableAutoLogon`：当前只支持 Blank 初始自动登录；空密码时同步写入空密码自动登录。

## 控制面板

安装后桌面出现 **“虚拟机”**。主流程自动编译 `src/VmController.cs`，复核 EXE、快捷方式存在且目标一致，不把另一次手工编译当成本次验收。

- **看屏幕**：打开或恢复 VMConnect 窗口。
- **开机**：后台静默应用资源并开机，不弹 PowerShell 黑窗口；内存预检不足时停止。
- **关机**：先弹出“确认正常关机”，默认选中“否”；用户明确选择“是”后才执行默认优雅关机，最多三次尝试，不使用 `-Force`、`-TurnOff` 或 `-Save`。
- 后台任务有 120 秒看门狗；超时结束本次 PowerShell 进程树、恢复按钮并显示错误，不会用强制断电掩盖超时。
- 页面下方可修改 CPU、内存、存储和 GPU 百分比。运行中保存会在下次开机前应用。
- 关闭控制面板或屏幕窗口不等于关闭虚拟机。
- **所有关机、虚拟机重新启动、主机重启或注销都必须先取得用户明确同意；用户取消或后台无法确认时，脚本停止且不执行电源操作。**
- CPU、固定内存和 GPU 分区在真正关机后释放；虚拟硬盘及其数据始终保留。

## Tailscale + 远程桌面

安装器只从 Tailscale 官方地址下载 **AMD64 MSI**，检查有效 Tailscale 数字签名、文件长度和 SHA256，通过临时文件校验后再执行 `msiexec /quiet /norestart`，避免 Session 0 中 EXE 安装器长期挂起。**登录由使用者自己完成**；`NeedsLogin` 时报告保持未完成，不会复用旧地址。

登录和交接按这几步走，部署 AI 必须一步步说清、不能跳步：

1. 部署 AI 在虚拟机里装好 Tailscale 后停下来。此时服务通常为 `NeedsLogin`，没有有效 `AuthURL`：部署 AI 可在管理员 PowerShell 运行 `.\install.ps1 -Stage TailscaleLink`，脚本会在客户机里触发 `tailscale login` 并返回官方登录链接 `AuthURL`（形如 `https://login.tailscale.com/a/...`）。**把这个链接原样发到聊天页面**，让使用者本人点开、登录自己的 Tailscale 账号并加入同一个私有网络；部署 AI 不替使用者登录、不索要密码或验证码。链接有时效，过期后重新执行 `-Stage TailscaleLink` 生成新链接。
2. 使用者登录完，回到部署对话里告诉部署 AI「Tailscale 登录好了」。部署 AI 使用同一份本地配置执行：

   ```powershell
   .\install.ps1 -Stage ResumeAfterTailscale
   ```

   这个阶段只回读状态，不替登录、不自动开机、不重新安装 MSI。
3. 部署 AI 重新读取虚拟机的 Tailscale 状态；只有 Tailscale 服务运行、`BackendState=Running`、`Self.Online=true` 且读到本机 100.x.x.x 地址，才确认 **Connected**。没登录成功就继续停在未完成，不许编造地址、不许复用旧地址。
4. 部署 AI 把仓库链接、虚拟机 Tailscale 地址、Windows 用户名填进一句话连接提示词，完整发给使用者；密码单独一行发，不写进提示词正文（Blank 空密码就写「密码：（空，直接回车）」）。
5. 使用者把这句完整提示词复制发给 Muse；若设置了密码则私聊单独发。Muse 按 `docs/muse-setup.md` 接入同一个私有网络、远程桌面连进虚拟机并实测。

安全红线：

1. **不要把 RDP 3389 映射到公网，不要在路由器上做端口转发。**
2. RDP/ICMP 防火墙规则只限主机私有 NAT 地址和 Tailscale CGNAT 网段。
3. 默认 Blank 空密码只用于私有 NAT / Tailscale 环境；客户机仅在主机私有 NAT 与 Tailscale CGNAT 网段开放 RDP/ICMP，3389 不映射公网。公网或不可信网络禁止使用空密码；需要密码时在配置中填写 `$GuestPassword` 或改用 Manual。
4. 不要提交 `.rdp`、本地配置、私人报告、Tailscale 状态、账号或任何凭据。

## GPU 驱动状态边界

已在 RTX 5070 Ti Laptop + NVIDIA 621.01 环境实测通过“完整驱动目录 + DriverStore 外关联运行库 + PnPUtil + `nvlddmkm` 服务 + MMIO”路线。决定性修复是把过低的 128 MiB / 512 MiB MMIO 调整为 3 GiB / 33280 MiB，并启用 `GuestControlledCacheTypes`；干净重启后设备 ProblemCode 0、`nvlddmkm=Running`、`nvidia-smi` 正常输出。`nvhvv.inf` 只作记录，不再作为阻断条件。

`Install-GpuDriver.ps1` 会生成当前主机的逐文件 SHA256 清单并执行复制、注册和验收；本次 223 个驱动文件与 53 个运行库的参考清单位于 `docs/manifests/`。官方完整安装包路线尚未独立实测成功，仍标记 **Blocked**。详见 [GPU-PV 说明](docs/GPU-PV说明.md)。

## GitHub 网络备选

默认使用 GitHub 官方地址，不依赖第三方镜像。当前仓库没有 Releases 附件；若当前网络无法访问 GitHub，可由使用者自行选择可信代理获取当前源码，并核对提交号和文件哈希。任何镜像或代理都不能用来绕过账号登录、泄露凭据或替换源码。

## 只读诊断（-Stage Doctor）

部署后或排查前可运行只读诊断：

```powershell
.\install.ps1 -Stage Doctor
```

- 只读检查主机管理员权限、Hyper-V、VM 状态/CPU/固定内存/检查点、AutomaticStart/StopAction、GPU 分区和配额、MMIO、私有网络/NAT/主机地址、网络冲突、驱动版本对比、主机空闲内存和磁盘。
- 虚拟机运行时再只读检查客户机静态 IP、路由、DNS 解析、RDP/NLA/空密码限制、防火墙规则、自动登录、NVIDIA 设备/`nvlddmkm`/`nvidia-smi`、Tailscale 状态和当前电源/屏保/锁屏/RDP 超时/更新重启策略。
- **不会启用 Windows 功能、不会创建或启动虚拟机、不会调用 GPU 复制/清单生成、不会写 `deployment-state.json`、不会改配置。** 虚拟机未运行或 Manual 模式没有凭据且未传 `-GuestCredential` 时，客户机检查直接标记 `SKIP`，不等待、不开机。
- 如果虚拟机网卡没有连接到配置的 `VmSwitchName`（例如仍接在 `Default Switch`），Doctor 会把报告顶层 `Managed` 标为 `false` 并在 `ManagedBasis` 写明依据；只有仓库专用的 `NetworkConfiguration`、客户机 `StaticIP`、`DefaultRoute`、`DnsConfigured` 和 `FirewallRules` 改为 `SKIP`，并保留实际只读观测值。客户机 GPU 三项（`GpuDevice`、`Nvlddmkm`、`NvidiaSmi`）只按虚拟机是否存在 GPU 分区适配器判定：有适配器时正常判 `OK`/`FAIL`，`Get-VMGpuPartitionAdapter` 返回 0 项时才标 `SKIP`。通用 RDP/NLA、自动登录、Tailscale 和稳定性现状检查继续执行。
- 终端输出默认把 Tailscale CGNAT 地址打码；完整报告写入 `DeploymentReportPath\doctor-<时间戳>.json`。
- 旧 `deployment-state.json` 缺少 `HostDriverVersion` / `HostDriverFolder` 时只报 `WARN`。新一次 GPU 安装成功会把 `DriverVersion` 和 `FolderName` 记录到状态中。

## 发版前必须通过的验收

- 新建 Blank 虚拟机后，确认客户机 `HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp\UserAuthentication` 最终为 `0`，并用真实 RDP 客户端以空密码经主机私有 NAT 和 Tailscale 各登录一次。当前 NLA 修复已修改，新建 VM 实测待完成；该验收未通过前不得发版。

## 验证

安装后可进行一次完整的“运行 → 正常关机 → 再开机”测试：

```powershell
.\scripts\Test-ResourceRelease.ps1 -ConfigPath .\config.local.ps1 -FromConfig
```

Manual 账户模式需要先在当前进程提供凭据：

```powershell
$credential = Get-Credential -UserName muse
.\scripts\Test-ResourceRelease.ps1 -ConfigPath .\config.local.ps1 -Credential $credential -FromConfig
```

验证包括 CPU、内存、动态存储、GPU 配额、客户机 NVIDIA 状态、关机内存归零、GPU 可用资源恢复和再次开机。测试不会强制断电，但会正常关闭并重新启动虚拟机，因此会先要求输入 `YES`；取消或未确认时不执行任何电源操作。

## Muse 连接话术

`prompts/muse-connect-one-line.txt` 是公开模板，只含占位符。主流程在 `DeploymentReportPath` 生成 `muse-connect-one-line.txt`、`muse-credentials.txt` 和私人状态文件；目录若位于仓库内，会在写入任何秘密前停止。仓库链接从本地配置或 Git remote 获取，Tailscale IPv4 从客户机实时状态读取；缺少任一项时报告 `NeedsLoginOrRepository`，不会编造完整话术。密码信息始终在单独文件中（Blank 空密码会明确写「空密码，直接回车」；Manual 模式写明「密码由使用者自行保管（部署脚本未保存）」）。

## 常见问题

部署和连接中踩过的坑都记录在 [docs/故障排查.md](docs/故障排查.md)，包括：无人值守安装未生效、静态 IP 未配置导致拿不到地址、Tailscale 在 Session 0 静默安装、GPU-PV Code 43（MMIO 过小）等。

## 文件结构

```text
MuseWindowsVM/
├─ install.ps1
├─ config.example.ps1
├─ src/VmController.cs
├─ scripts/Common.ps1
├─ scripts/Doctor.ps1
├─ scripts/Create-VM.ps1
├─ scripts/Configure-Resources.ps1
├─ scripts/Install-GpuDriver.ps1
├─ scripts/Install-Controller.ps1
├─ scripts/Test-ResourceRelease.ps1
├─ README.md
├─ LICENSE
├─ .gitignore
├─ prompts/muse-connect-one-line.txt
└─ docs/
   ├─ muse-setup.md
   ├─ 硬件要求.md
   ├─ GPU-PV说明.md
   ├─ 故障排查.md
   └─ manifests/
      ├─ nvidia-621.01-driver-manifest.json
      └─ nvidia-621.01-runtime-manifest.json
```

## 许可证与第三方组件

仓库中的脚本和控制面板源码使用 MIT License。Windows、NVIDIA 驱动和 Tailscale 各自遵循其官方许可；本项目不分发这些二进制组件。Windows 激活和软件账号由使用者自行负责。
