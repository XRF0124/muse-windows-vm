[CmdletBinding()]
param(
    [string]$ConfigPath,
    [switch]$AcceptConfiguration,
    [switch]$ValidateOnly,
    [switch]$SkipGpuDriver,
    [switch]$SkipTailscale,
    [switch]$RunResourceTests
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$sourceRoot = $PSScriptRoot

function Assert-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw '请用管理员身份打开 Windows PowerShell，再运行 install.ps1。'
    }
}

function Enable-HyperVIfNeeded {
    $feature = Get-WindowsOptionalFeature -Online -FeatureName 'Microsoft-Hyper-V-All' -ErrorAction SilentlyContinue
    if (-not $feature) { $feature = Get-WindowsOptionalFeature -Online -FeatureName 'Microsoft-Hyper-V' -ErrorAction Stop }
    if ($feature.State -ne 'Enabled') {
        Write-Host '正在启用 Hyper-V，可能需要重启…'
        $result = Enable-WindowsOptionalFeature -Online -FeatureName $feature.FeatureName -All -NoRestart -ErrorAction Stop
        if ($result.RestartNeeded) {
            Write-Warning 'Hyper-V 已启用。请重启电脑，然后再次运行本脚本；脚本会跳过已经完成的步骤。'
            exit 10
        }
    }
    $management = Get-WindowsOptionalFeature -Online -FeatureName 'Microsoft-Hyper-V-Management-PowerShell' -ErrorAction SilentlyContinue
    if ($management -and $management.State -ne 'Enabled') {
        Enable-WindowsOptionalFeature -Online -FeatureName 'Microsoft-Hyper-V-Management-PowerShell' -All -NoRestart -ErrorAction Stop | Out-Null
    }
    if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) {
        throw 'Hyper-V 管理模块仍不可用。请重启后重试。'
    }
}

function Get-GuestCredential {
    if ($GuestAccountMode -eq 'Blank') {
        return New-Object System.Management.Automation.PSCredential(".\$GuestUserName", (New-Object System.Security.SecureString))
    }
    Write-Host 'Manual 模式不会把密码写入文件。请在虚拟机窗口完成 muse 本地账户创建。'
    Start-Process -FilePath "$env:SystemRoot\System32\vmconnect.exe" -ArgumentList 'localhost', $VmName | Out-Null
    Read-Host '完成 Windows 基础安装和 muse 账户创建后，按回车继续'
    return Get-Credential -UserName $GuestUserName -Message '输入虚拟机 muse 账户密码（只保存在当前内存中）'
}

function Wait-GuestReady {
    param([System.Management.Automation.PSCredential]$GuestCredential)
    $deadline = (Get-Date).AddMinutes(30)
    $lastError = $null
    while ((Get-Date) -lt $deadline) {
        try {
            Invoke-Command -VMName $VmName -Credential $GuestCredential -ScriptBlock { $true } -ErrorAction Stop | Out-Null
            return
        } catch {
            $lastError = $_.Exception.Message
            Write-Host '等待 Windows 完成安装和首次登录…'
            Start-Sleep -Seconds 20
        }
    }
    throw "等待虚拟机就绪超时：$lastError"
}

function Install-TailscaleClient {
    param([System.Management.Automation.PSCredential]$GuestCredential)
    $downloadDirectory = Join-Path $RuntimeDataPath 'Downloads'
    New-Item -ItemType Directory -Path $downloadDirectory -Force | Out-Null
    $installer = Join-Path $downloadDirectory 'tailscale-setup-latest.exe'
    Write-Host '正在从 Tailscale 官方地址下载客户端（不会保存到仓库）…'
    Invoke-WebRequest -Uri 'https://pkgs.tailscale.com/stable/tailscale-setup-latest.exe' -OutFile $installer -UseBasicParsing -ErrorAction Stop
    $session = New-PSSession -VMName $VmName -Credential $GuestCredential -ErrorAction Stop
    try {
        $guestDirectory = 'C:\ProgramData\MuseWindowsVM\Tailscale'
        Invoke-Command -Session $session -ScriptBlock {
            param($Path)
            New-Item -ItemType Directory -Path $Path -Force | Out-Null
        } -ArgumentList $guestDirectory
        $guestInstaller = Join-Path $guestDirectory 'tailscale-setup.exe'
        Copy-Item -ToSession $session -LiteralPath $installer -Destination $guestInstaller -Force -ErrorAction Stop
        Invoke-Command -Session $session -ScriptBlock {
            param($Path)
            $process = Start-Process -FilePath $Path -ArgumentList '/S' -PassThru -Wait -ErrorAction Stop
            if ($process.ExitCode -ne 0) { throw "Tailscale 安装程序退出代码：$($process.ExitCode)" }
        } -ArgumentList $guestInstaller -ErrorAction Stop
    } finally {
        Remove-PSSession $session -ErrorAction SilentlyContinue
    }
    Write-Host 'Tailscale 客户端已安装。请由使用者在虚拟机内自行登录，脚本不会读取账号或登录状态。'
}

try {
    Assert-Administrator
    if (-not $ConfigPath) {
        $local = Join-Path $sourceRoot 'config.local.ps1'
        $ConfigPath = if (Test-Path -LiteralPath $local) { $local } else { Join-Path $sourceRoot 'config.example.ps1' }
    }
    if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "配置文件不存在：$ConfigPath" }
    . $ConfigPath
    if ($GuestAccountMode -notin @('Manual', 'Blank')) { throw 'GuestAccountMode 只能是 Manual 或 Blank。' }
    Enable-HyperVIfNeeded

    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    $gpu = Get-CimInstance Win32_VideoController | Where-Object { $_.Name -match 'NVIDIA' } | Select-Object -First 1
    $logical = [int]$cpu.NumberOfLogicalProcessors
    $effectiveCpu = if ($CpuCount -gt 0) { $CpuCount } else { [Math]::Max(1, [int][Math]::Floor($logical * $CpuPercent / 100.0)) }
    Write-Host ''
    Write-Host '================ MuseWindowsVM 配置确认 ================'
    Write-Host "CPU：$($cpu.Name)；主机 $logical 线程，虚拟机 $effectiveCpu 线程"
    Write-Host "GPU：$($gpu.Name)；驱动 $($gpu.DriverVersion)；GPU-PV $GpuPercent%"
    Write-Host "内存：$MemoryGB GB；存储：$StorageGB GB 动态扩展；虚拟机：$VmName"
    Write-Host "账户模式：$GuestAccountMode；自动登录：$EnableAutoLogon"
    Write-Host '范围：仅 Windows VM、资源、GPU-PV、控制面板、Tailscale 和 RDP；不安装其他应用软件。'
    if ($GuestAccountMode -eq 'Blank') {
        Write-Warning '空密码和关闭 NLA 会降低安全性。禁止把 3389 映射到公网，只允许通过 Tailscale 私有网络连接。'
    }
    if ($ValidateOnly) {
        & (Join-Path $sourceRoot 'scripts\Create-VM.ps1') -ConfigPath $ConfigPath -ValidateOnly
        & (Join-Path $sourceRoot 'scripts\Install-GpuDriver.ps1') -ConfigPath $ConfigPath -DetectOnly
        exit 0
    }
    if (-not $AcceptConfiguration) {
        $answer = Read-Host '确认以上配置并开始？输入 YES 继续'
        if ($answer -ne 'YES') { throw '已取消，未创建或修改虚拟机。' }
    }

    New-Item -ItemType Directory -Path $RuntimeDataPath -Force | Out-Null
    $effectiveConfig = Join-Path $RuntimeDataPath 'config.local.ps1'
    if ([IO.Path]::GetFullPath($ConfigPath) -ne [IO.Path]::GetFullPath($effectiveConfig)) {
        Copy-Item -LiteralPath $ConfigPath -Destination $effectiveConfig -Force
    }
    $vm = Get-VM -Name $VmName -ErrorAction SilentlyContinue
    if (-not $vm) {
        & (Join-Path $sourceRoot 'scripts\Create-VM.ps1') -ConfigPath $effectiveConfig | Out-Null
    } else {
        Write-Host "检测到 $VmName 已存在，跳过创建，不覆盖硬盘或系统。"
    }
    if ((Get-VM -Name $VmName).State -ne 'Running') {
        & (Join-Path $sourceRoot 'scripts\Configure-Resources.ps1') -Action Start -ConfigPath $effectiveConfig -FromConfig | Out-Null
    }

    $credential = Get-GuestCredential
    Wait-GuestReady -GuestCredential $credential
    Get-VMDvdDrive -VMName $VmName -ErrorAction SilentlyContinue | Where-Object { $_.Path -like '*MuseWindowsVM-Answer.iso' } | Set-VMDvdDrive -Path $null -ErrorAction SilentlyContinue

    if (-not $SkipGpuDriver -and $GpuPercent -gt 0) {
        & (Join-Path $sourceRoot 'scripts\Install-GpuDriver.ps1') -ConfigPath $effectiveConfig -Credential $credential | Out-Null
    }
    & (Join-Path $sourceRoot 'scripts\Install-Controller.ps1') -ConfigPath $effectiveConfig -SourceRoot $sourceRoot | Out-Null

    if ($InstallTailscale -and -not $SkipTailscale) {
        Install-TailscaleClient -GuestCredential $credential
    }
    if ($RunResourceTests) {
        & (Join-Path $sourceRoot 'scripts\Test-ResourceRelease.ps1') -ConfigPath $effectiveConfig -Credential $credential
    }

    Write-Host ''
    Write-Host 'MuseWindowsVM 安装流程完成。'
    Write-Host '1. 桌面打开“虚拟机”：看屏幕、静默开机、正常关机。'
    Write-Host '2. 在虚拟机里自行登录 Tailscale，再使用远程桌面连接其 Tailscale 地址。'
    Write-Host '3. 不要映射公网 3389；其他官方软件和账号由使用者自行安装、登录。'
} catch {
    Write-Error $_.Exception.Message -ErrorAction Stop
}
