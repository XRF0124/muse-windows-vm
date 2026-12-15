# MuseWindowsVM 示例配置。复制为 config.local.ps1 后修改；config.local.ps1 已被 Git 忽略。

# 虚拟机与安装位置（仅新建虚拟机时使用 StoragePath；已有虚拟机不会被自动搬移）
$VmName = 'MuseWindowsVM'
$VmStoragePath = 'D:\MuseWindowsVM-Data'
$WindowsIsoPath = 'D:\ISO\Windows11.iso'
# auto 自动选择官方 ISO 中的 Windows 11 专业版（兼容中英文版本名）；也可填完整 ImageName。
$WindowsImageName = 'auto'
$TimeZone = 'China Standard Time'

# CPU：默认使用主机逻辑处理器的 50%。CpuCount=0 表示按百分比自动计算。
# 若 CpuCount 设为大于 0 的整数，则优先使用固定逻辑处理器数。
$CpuPercent = 50
$CpuCount = 0

# 固定内存和动态扩展虚拟硬盘。存储只能在保留数据的前提下扩容，不能自动缩小。
$MemoryGB = 16
$StorageGB = 80
$HostMinimumFreeMemoryGB = 4

# NVIDIA GPU-PV：60 表示 60%；设为 0 表示不向虚拟机分配 NVIDIA GPU-PV。
$GpuPercent = 60

# 私有 NAT 网络。不要把 RDP 3389 映射到公网或路由器端口。
$VmSwitchName = 'MuseWindowsVM-NAT'
$NatName = 'MuseWindowsVM-NAT'
$HostNatAddress = '192.168.210.1'
$NatPrefix = '192.168.210.0/24'

# muse 专用账户：Manual 由使用者在 OOBE 中自行创建账户并设置密码；
# Blank 创建空密码 muse 账户，可降低自动化门槛，但安全性更低，只允许配合 Tailscale 使用。
$GuestAccountMode = 'Manual' # 可选：Manual / Blank
$GuestUserName = 'muse'
$EnableAutoLogon = $false    # 当前仅 Blank 模式支持自动配置自动登录

# 仅从 Tailscale 官方地址下载并安装客户端；登录由使用者自己完成。
$InstallTailscale = $true

# 控制面板与运行时配置位置。不会保存账号、密码或登录状态。
$ControllerInstallPath = "$env:ProgramFiles\MuseWindowsVM"
$RuntimeDataPath = "$env:ProgramData\MuseWindowsVM"
