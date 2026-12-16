# 更新记录

本项目按部署实测持续迭代；所有真实密码、Tailscale 地址、NAT 地址和私人报告只保存在仓库外，不写入本仓库。

## 阶段 B 第 1 批补充修正 2

- **Doctor `Managed` 标记**：报告顶层新增 `Managed`（是否仓库托管网络）和 `ManagedBasis`（判定依据，记录虚拟机网卡交换机、配置的 `VmSwitchName` 及是否匹配）。
- **缩小网络类 `SKIP` 范围**：只有 `NetworkConfiguration`、`StaticIP`、`DefaultRoute`、`DnsConfigured`、`FirewallRules` 在虚拟机网卡不在配置的 `VmSwitchName` 上时标 `SKIP`。
- **GPU 三项独立判定**：`GpuDevice`、`Nvlddmkm`、`NvidiaSmi` 改为按 `Get-VMGpuPartitionAdapter` 是否返回适配器判定；有适配器就正常判 `OK`/`FAIL`，返回 0 项时才标 `SKIP`，不再因网卡不在仓库交换机上而跳过。

## 阶段 B 第 1 批补充修正

- **Doctor 对非本仓库托管 VM 的检查范围**：虚拟机网卡不在配置的 `VmSwitchName` 上时，仓库专用的网络配置、客户机静态 IP/默认路由/DNS 配置、Muse 防火墙和客户机 GPU 驱动交付检查标记为 `SKIP`，并在 Message/Evidence 中保留实际只读观测值；不再把这些非仓库部署差异报成 `FAIL`。通用 RDP/NLA、自动登录、Tailscale 和稳定性检查继续执行。
- **提交拆分**：第 1 批按 NLA、防火墙规则、Manual 密码策略、网络冲突预检、Doctor、文档拆为独立提交，拆分前后的文件内容完全一致。

## 阶段 B 第 1 批 — NLA、Manual、防火墙、网络预检与只读 Doctor

- **NLA 最终状态修正（已修改，新建 VM 实测待完成）**：`Set-MuseGuestNetworkAndIdentity` 按有效密码写入 DWord 并回读：Blank 空密码最终 `UserAuthentication=0`，非 Blank（含 Manual）为 `1`。同时统一以 DWord 写入 `fDenyTSConnections=0` 和 `LimitBlankPasswordUse`。代码已修改，但尚未在新建 Blank VM 上完成最终值回读和真实 RDP 空密码登录验收；发版前必须通过该验收。
- **防火墙规则统一**：无人值守规则与 Configure 统一命名为 `Muse RDP private networks` / `Muse ICMP private networks`；Configure 只清理这三个确切旧规则名（含 `Muse RDP Tailscale only`）后重建，不触碰其他规则。
- **Manual 模式纠正**：不再重置 OOBE 密码，不再把密码写入 `deployment-state.json`；`muse-credentials.txt` 写明“密码由使用者自行保管”。无保存凭据时 `TailscaleLink`、`ResumeAfterTailscale` 要求显式传入 `-GuestCredential`，`Doctor` 将客户机检查标为 `SKIP`。
- **网络冲突只读预检**：新增 `Get-MuseNetworkConflictReport` / `Assert-MuseNetworkConflictFree`，检查与主机所有非回环 IPv4 网卡及 NetNat 的重叠，排除当前 NAT vEthernet 自身；供 `New-PrivateNetwork`、`Create-VM.ps1 -ValidateOnly` 和 `Doctor` 共用。
- **新增 `-Stage Doctor`**：只读检查主机与客户机（仅 VM 运行时）；不调用 `Assert-MuseHyperVReady`、不调用 GPU `-DetectOnly`、不等待客户机会话（`Start-Job` + `Wait-Job -Timeout` 短超时兜底），不写状态、不改配置、不执行电源操作。终端输出默认打码 Tailscale 地址，完整结果写到 `DeploymentReportPath\doctor-<时间戳>.json`。
- **GPU 状态函数复用**：`Get-MuseHostNvidiaDriver`、`Get-GuestGpuState`、`Test-GuestGpuState` 移到 `scripts/Common.ps1`；`Get-GuestGpuState` 增加 `-NoDelay`，供 `-VerifyOnly` 与 Doctor 共用。GPU 安装成功输出增加 `DriverVersion`、`FolderName`，部署流程写入 `HostDriverVersion`、`HostDriverFolder`；旧状态缺字段在 Doctor 中只报 `WARN`。
- **文档**：`docs/muse-setup.md` 增加截图前轻移鼠标、全黑等 1 秒重截、点击前先截图确认前台窗口标题、RDP 客户端使用 100% 缩放参数；未宣称黑屏已修复。
- 本批不包含 ADK 替代模式、guest 侧缩放注册表、稳定性写入（第 2 批）及硬件/DNS 配置项（第 3 批）。

## 文档细节校正

- 修正 `docs/硬件要求.md` 中重复的停止条件条目。
- 去掉 `docs/故障排查.md` 对仓库中不存在的 `Test-MuseInstallFlow.ps1` 的引用。
- README 与故障排查中的 GitHub 网络说明改为当前状态：仓库暂无 Releases，使用可信代理时核对提交号和文件哈希。

## 文档去品牌化 — 仓库只讲部署与连接

- `README.md` 去掉具体第三方应用名称，改为统一表述“不安装任何第三方应用软件”；删除与连接无关的社交软件风控提示段。
- 部署提示词改为“不要安装任何第三方应用软件”，连接提示词保持不变。
- 新增“常见问题”入口，指向 `docs/故障排查.md`。

## 18b5ef9 — Tailscale 登录链接阶段

- 新增 `install.ps1 -Stage TailscaleLink`：客户机 Tailscale 为 `NeedsLogin` 时触发 `tailscale login` 并返回官方 `AuthURL`，供部署 AI 原样发到聊天页面。
- 使用者本人点开链接登录同一个 Tailscale 私有网络；部署 AI 不代替登录、不索要密码或验证码。
- `README.md` 与 `docs/故障排查.md` 补充“把登录链接发到聊天页面”的完整步骤；链接过期可重新执行 `-Stage TailscaleLink`。
- 使用者回复“登录好了”后仍用 `install.ps1 -Stage ResumeAfterTailscale` 回读 `Connected` 与 `100.x.x.x`，再生成交接话术。

## 58396bf — 真实部署问题修复与空密码模式

- **Blank 模式空密码**：不再擅自生成随机强密码；`muse` 保持空密码并同步自动登录，`LimitBlankPasswordUse=0` 仅配合私有 NAT / Tailscale 防火墙使用。显式填写 `$GuestPassword`（仅 Blank 模式）才会设置密码；Manual 模式不改写 OOBE 密码且不保存密码。
- **空密码登录处理**：新增 `New-MuseInitialGuestCredential`，修复 PowerShell 5.1 拒绝 `ConvertTo-SecureString -String ''` 的问题；`ResumeAfterTailscale` 复用该函数。
- **交接话术**：空密码时明确写“密码为空（登录时直接回车）”，密码信息仍单独保存在私人凭据文件；更新 `prompts/muse-connect-one-line.txt`、`docs/muse-setup.md`。
- **UEFI 启动失败**：重打包 ISO 优先使用 `efisys_noprompt.bin`，避免无人值守时卡在“按任意键”。
- **安装停在产品密钥页**：`autounattend.xml` 补默认公开 KMS 客户端安装密钥，可用 `$WindowsProductKey` 覆盖（仅通过安装界面，不代表激活）。
- **安装停在分区选择 / C 盘 RAW**：移除 GPT/UEFI 无效的 `<Active>true</Active>`；安装版本改用 `/IMAGE/INDEX` 选择。
- **oscdimg 输出污染 JSON**：用 `Start-Process` 分离 stdout/stderr。
- **缺少函数报错**：补 `Convert-MuseSecureString` 并加入离线回归。
- **静态 IP 配置断开 PowerShell Direct**：改为先添加新 IPv4 再删除旧地址，先清理旧默认路由再添加新网关。
- **文档**：`docs/故障排查.md` 记录上述全部真实部署问题与修复；README、配置模板同步说明。

## 1586b2d — 部署流程补强

- Tailscale 仅在服务运行、`BackendState=Running`、`Self.Online=true` 且读到 `100.x.x.x` 时才判定 Connected；未登录保持未完成，不复用旧地址。
- CPU / 内存 / 存储 / GPU 配置同步写入控制面板运行时 `resources.json`。
- 增加私有 NAT 网段不一致时的写操作前阻断。
- README 补充 ADK 自动无人值守与 Manual 手动安装两条路线。

## a372e23 — 基线版本

- 一句话部署骨架：Hyper-V 检查、虚拟机创建、Unattend Windows 安装、GPU-PV、控制面板“虚拟机”入口、Tailscale + RDP 防火墙、仓库外私人报告。
- GPU-PV 采用完整驱动目录 + 关联运行库 + PnPUtil + `nvlddmkm` 自动服务 + 3GiB/33280MiB MMIO + `GuestControlledCacheTypes`。
- 官方完整 NVIDIA 安装包路线仍标记为未验证（Blocked）。