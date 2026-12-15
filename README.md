# MuseWindowsVM

## 可直接复制的提示词

发给豆包的一句话部署提示词（先把占位符换成实际 GitHub 仓库链接）：

```text
请按仓库 <GitHub 仓库链接> 的 README，在我的 Intel CPU + NVIDIA 显卡 Windows 电脑上部署通用 Muse Windows VM：复制 config.example.ps1 为 config.local.ps1，先让我确认 CPU、内存、存储和 GPU 配额，再启用 Hyper-V、创建虚拟机、配置 GPU-PV、控制面板和 Tailscale + RDP；不要安装微信、豆包、剪映或其他应用软件，不要替我登录任何账号，不要上传本地磁盘或敏感文件，不要把 3389 映射公网；任何重启、关机、注销动作执行前都必须先停下来征求我的明确同意，我不同意就不执行，Hyper-V 需要重启时只提示我自己操作；部署完成后列出实测结果和未测项目，并把仓库外真实 Muse 连接话术完整发给我，密码单独一行。
```

部署完成后发给 Muse 的一句话连接提示词（真实值只填在仓库外，公开仓库保留占位符）：

```text
我给你分了一台本地 Windows 虚拟机，仓库是 <GitHub 仓库链接>，虚拟机 Tailscale 地址是 <100.x.x.x>，Windows 用户名是 <muse>，密码私聊单独给你，你先打开仓库读 docs/muse-setup.md，按手册把远程这一套一次配好：接 Tailscale 进同一个私有网络、远程桌面连进来截图实测能看屏幕点鼠标打字、配好新消息检测和断线自动重连，只操作这台虚拟机不碰我的主桌面，涉及登录扫码验证码付款停下来叫我，配完向我汇报结果。
```

Muse 的完整配置手册原文见 [docs/muse-setup.md](docs/muse-setup.md)。

在支持的 Windows 主机上自动重建一台通用 Windows 11 Hyper-V 虚拟机，供 Muse 通过 **Tailscale + 远程桌面**使用。

项目只处理虚拟机创建、资源配置、NVIDIA GPU-PV、控制面板和连接这一层。**不是微信机器人，也不是任何社交或办公软件的开箱即用镜像。**虚拟机建好后，使用者自行安装需要的官方软件并登录自己的账号。

## 不包含的内容

- 不附带 Windows ISO、虚拟机硬盘、NVIDIA 驱动包或任何软件安装包。
- 不默认安装微信、豆包、剪映或其他第三方应用软件。
- 不包含账号、密码、真实 IP、远程连接文件、登录状态、聊天记录、截图和个人文件。
- 不替你登录 Tailscale、GitHub 或虚拟机中的任何账号。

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
| 账户 | Manual | 使用者自行创建 muse 账户，不保存密码 |
| Tailscale | 安装官方客户端 | 登录由使用者完成 |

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

安装脚本会展示 CPU、显卡、驱动版本和资源摘要，要求确认。也可以先只检查：

```powershell
.\install.ps1 -ValidateOnly
```

脚本会检查并按需启用 Hyper-V，启用功能始终使用 `-NoRestart`；如果 Windows 需要重启，脚本只提示，由用户明确同意后自行重启，然后再运行同一命令。它不会执行主机重启、主机断电或注销。随后创建第 2 代虚拟机、动态 VHDX、私有 NAT 交换机、安全启动和 vTPM，并使用官方 ISO 与运行时生成的应答 ISO 安装 Windows。

安装程序不会把本地密码写入仓库。`Manual` 模式下，使用者在 OOBE 中自行创建 `muse` 账户；后续凭据通过 `Get-Credential` 只读入内存。

## 配置说明

集中修改 `config.local.ps1`，模板是 `config.example.ps1`。`config.local.ps1` 已被 `.gitignore` 排除。

- `CpuPercent = 50`、`CpuCount = 0`：按主机线程百分比计算；`CpuCount > 0` 时优先使用固定数量。
- `MemoryGB = 16`：默认给主机至少保留 4GB，可在配置中调整保留量。
- `StorageGB = 80`：仅创建时决定初始容量；已有虚拟机只能安全扩容，不能自动缩小。
- `VmStoragePath`：仅创建时决定存储位置，不会自动搬移已有虚拟机。
- `GpuPercent = 60`：NVIDIA 显存、计算、编码、解码分区使用同一百分比。
- `GuestAccountMode = 'Manual'`：推荐，不在自动应答文件中创建空密码账户。
- `GuestAccountMode = 'Blank'`：可选空密码自动化，必须理解并承担安全风险。
- `EnableAutoLogon`：当前只支持 Blank 模式自动配置。

## 控制面板

安装后桌面出现 **“虚拟机”**：

- **看屏幕**：打开或恢复 VMConnect 窗口。
- **开机**：后台静默应用资源并开机，不弹 PowerShell 黑窗口。
- **关机**：先弹出“确认正常关机”，默认选中“否”；用户明确选择“是”后才执行正常关机，不使用 `Stop-VM -Force`，并复核内存和 GPU 分区释放。
- 页面下方可修改 CPU、内存、存储和 GPU 百分比。运行中保存会在下次开机前应用。
- 关闭控制面板或屏幕窗口不等于关闭虚拟机。
- **所有关机、虚拟机重新启动、主机重启或注销都必须先取得用户明确同意；用户取消或后台无法确认时，脚本停止且不执行电源操作。**
- CPU、固定内存和 GPU 分区在真正关机后释放；虚拟硬盘及其数据始终保留。

## Tailscale + 远程桌面

安装器只会从 Tailscale 官方地址下载客户端并安装，**登录由使用者自己完成**。随后使用虚拟机 Tailscale 地址进行远程桌面连接。

安全红线：

1. **不要把 RDP 3389 映射到公网，不要在路由器上做端口转发。**
2. 自动生成的 RDP 防火墙规则只限 Tailscale CGNAT 网段。
3. Blank 模式会关闭空密码限制和 NLA，仅用于你完全控制的私有实验环境；公网或不可信网络禁止使用。
4. 不要提交 `.rdp`、本地配置、Tailscale 状态、账号或任何凭据。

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

`prompts/muse-connect-one-line.txt` 是公开模板，只含 `<GitHub 仓库链接>`、`<100.x.x.x>` 和 `<muse>` 占位符。部署后的真实话术应在**仓库外**生成并单独交付，避免把真实 Tailscale 地址提交到公开仓库。密码始终单独一行告知，不写进连接话术或任何仓库文件。

## 社交账号风险提示

本项目不提供任何社交账号自动化。即使使用者在虚拟机里自行安装官方社交软件，多开、异常登录、自动化操作或环境伪装仍可能触发平台风控，存在**限制登录或封号风险**。不建议照着把主号迁入虚拟机；如确有隔离测试需求，只使用自己拥有且可承受风险的小号，并遵守平台规则。

## 文件结构

```text
MuseWindowsVM/
├─ install.ps1
├─ config.example.ps1
├─ src/VmController.cs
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
   └─ 故障排查.md
```

## 许可证与第三方组件

仓库中的脚本和控制面板源码使用 MIT License。Windows、NVIDIA 驱动和 Tailscale 各自遵循其官方许可；本项目不分发这些二进制组件。Windows 激活和软件账号由使用者自行负责。
