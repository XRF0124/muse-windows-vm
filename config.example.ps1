# MuseWindowsVM 示例配置。复制为 config.local.ps1 后修改；config.local.ps1 已被 Git 忽略。

# 虚拟机与安装位置（仅新建虚拟机时使用 VmStoragePath；已有虚拟机不会被自动搬移）
$VmName = 'MuseWindowsVM'
$VmStoragePath = 'D:\MuseWindowsVM-Data'
$WindowsIsoPath = 'D:\ISO\Windows11.iso'
# auto 自动选择官方 ISO 中的 Windows 11 专业版（兼容中英文版本名）；也可填完整 ImageName。
$WindowsImageName = 'auto'
# 可选：Windows 11 产品密钥（只用于跳过无人值守安装的“产品密钥”页面）。
# 留空时使用微软公开的 Windows 11 专业版 KMS 客户端安装密钥，不代表已激活。
$WindowsProductKey = ''
$TimeZone = 'China Standard Time'
# Unattend 需要微软官方 Windows ADK 中的 oscdimg.exe；Manual 由用户完成安装界面，不需要重打包 ISO。
# 选择 Manual 时还必须设置 GuestAccountMode='Manual'、EnableAutoLogon=$false，并按 README 的手动步骤传入凭据。
$WindowsInstallMode = 'Unattend' # 可选：Unattend / Manual

# CPU：默认使用主机逻辑处理器的 50%。CpuCount=0 表示按百分比自动计算。
$CpuPercent = 50
$CpuCount = 0

# 固定内存和动态扩展虚拟硬盘。开机前会按“当前可用内存”再次预检，而不只看主机总内存。
$MemoryGB = 16
$StorageGB = 80
$HostMinimumFreeMemoryGB = 4

# NVIDIA GPU-PV：60 表示 60%；设为 0 表示不向虚拟机分配 GPU-PV。
$GpuPercent = 60

# 私有 NAT /24 网络。留空时主机自动使用网段 .1、客户机使用 .10；不要写公网映射。
$VmSwitchName = 'MuseWindowsVM-NAT'
$NatName = 'MuseWindowsVM-NAT'
$NatPrefix = '192.168.220.0/24'
$HostNatAddress = ''
$GuestIpAddress = ''
$GuestDnsServers = @('1.1.1.1', '8.8.8.8')

# muse 专用账户：Manual 由使用者在 OOBE 中自行创建账户并设置密码（脚本不重置、不保存密码）；
# Blank 创建空密码 muse 账户，主流程保持空密码并同步自动登录，只允许配合私有 NAT / Tailscale 使用。
$GuestAccountMode = 'Blank' # 可选：Manual / Blank；Blank 保持空密码，不会擅自改成随机强密码。
$GuestUserName = 'muse'
$EnableAutoLogon = $true     # 当前仅 Blank 模式支持初始自动登录。
$GuestPassword = ''          # 仅 Blank 模式生效：留空 = 保持空密码；显式填写才改成该密码。Manual 模式忽略此值且不保存密码。不要提交真实密码。
$GuestInstallTimeoutMinutes = 60

# 仅从 Tailscale 官方地址下载并安装 AMD64 MSI；登录由使用者自己完成。
$InstallTailscale = $true
$TailscaleMsiUrl = 'https://pkgs.tailscale.com/stable/tailscale-setup-latest-amd64.msi'
$TailscaleMsiSha256 = ''     # 可选：在本地配置中锁定官方包 SHA256；空值仍强制检查有效 Tailscale 数字签名。

# 控制面板与运行时配置位置。运行时配置不保存 Tailscale 或第三方账号登录状态。
$ControllerInstallPath = "$env:ProgramFiles\MuseWindowsVM"
$RuntimeDataPath = "$env:ProgramData\MuseWindowsVM"
# 真实 NAT/Tailscale 地址、Windows 密码和 Muse 话术只写到仓库外的此目录。
$DeploymentReportPath = 'D:\MuseWindowsVM-Data\Reports'

# 只用于仓库外的部署报告。保留占位符时会尝试读取本地 git remote；仍无法确定则标记 Blocked。
# 如需手动填写，请在 config.local.ps1 中设置，不要修改本示例文件。
$RepositoryUrl = '<GitHub 仓库链接>'
