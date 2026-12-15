[CmdletBinding()]
param(
    [string]$ConfigPath,
    [System.Management.Automation.PSCredential]$Credential,
    [switch]$DetectOnly,
    [switch]$VerifyOnly,
    [switch]$ForceCopy,
    [switch]$NoRestart,
    # 仅在用户刚刚明确同意本次虚拟机关机并重新启动后传入。
    [switch]$AcceptPowerAction
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Get-HostNvidiaDriver {
    $video = Get-CimInstance Win32_VideoController | Where-Object { $_.Name -match 'NVIDIA' } | Select-Object -First 1
    if (-not $video) { throw '未检测到 NVIDIA 显卡。' }
    $amd = Get-CimInstance Win32_VideoController | Where-Object {
        $_.PNPDeviceID -match 'VEN_1002' -or $_.Name -match '\bAMD\b|\bRadeon\b'
    }
    if ($amd) { throw '检测到 AMD 显卡。当前项目只支持 Intel CPU + NVIDIA GPU-PV，已停止。' }
    if (-not (Get-VMHostPartitionableGpu -ErrorAction Stop | Where-Object { $_.Name -match 'VEN_10DE' })) {
        throw '当前 NVIDIA 显卡或驱动不支持 GPU-PV。'
    }
    $signed = Get-CimInstance Win32_PnPSignedDriver | Where-Object { $_.DeviceID -eq $video.PNPDeviceID } | Select-Object -First 1
    if (-not $signed -or -not $signed.InfName) { throw '无法确定当前 NVIDIA 设备正在使用的 INF 驱动。' }
    $onlineDrivers = Get-WindowsDriver -Online -Driver $signed.InfName -ErrorAction Stop
    $driver = $onlineDrivers | Where-Object { $_.HardwareDescription -eq $video.Name } | Select-Object -First 1
    if (-not $driver) { $driver = $onlineDrivers | Select-Object -First 1 }
    if (-not $driver -or -not $driver.OriginalFileName) { throw 'DISM 无法返回 NVIDIA 驱动的原始 DriverStore 路径。' }
    $sourceInf = $driver.OriginalFileName
    $sourceDirectory = Split-Path -Parent $sourceInf
    $storeRoot = [IO.Path]::GetFullPath((Join-Path $env:SystemRoot 'System32\DriverStore\FileRepository'))
    $fullSource = [IO.Path]::GetFullPath($sourceDirectory)
    if (-not $fullSource.StartsWith($storeRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw '检测到的驱动不在 Windows DriverStore 中，已停止复制。'
    }
    if (-not (Test-Path -LiteralPath $sourceInf)) { throw "驱动 INF 不存在：$sourceInf" }
    if (-not (Test-Path -LiteralPath (Join-Path $sourceDirectory 'nvlddmkm.sys'))) {
        throw '驱动目录缺少 nvlddmkm.sys，可能不是完整的 NVIDIA 显示驱动。'
    }
    $files = Get-ChildItem -LiteralPath $sourceDirectory -Recurse -File -ErrorAction Stop
    return [pscustomobject]@{
        GpuName = $video.Name
        DriverVersion = $video.DriverVersion
        InfName = $signed.InfName
        SourceInf = $sourceInf
        SourceDirectory = $sourceDirectory
        FolderName = Split-Path -Leaf $sourceDirectory
        FileCount = $files.Count
        SizeBytes = [uint64](($files | Measure-Object -Property Length -Sum).Sum)
    }
}

function Get-GuestCredential {
    if ($Credential) { return $Credential }
    if ($GuestAccountMode -eq 'Blank') {
        return New-Object System.Management.Automation.PSCredential(".\$GuestUserName", (New-Object System.Security.SecureString))
    }
    throw 'Manual 账户模式需要使用 -Credential 在内存中传入 muse 凭据；脚本不会读取或保存密码文件。'
}

function Wait-Guest {
    param([System.Management.Automation.PSCredential]$GuestCredential, [int]$TimeoutSeconds = 240)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastError = $null
    while ((Get-Date) -lt $deadline) {
        try {
            return Invoke-Command -VMName $VmName -Credential $GuestCredential -ScriptBlock {
                Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -match 'NVIDIA' } | Sort-Object @{ Expression = { if ($_.Status -eq 'OK') { 0 } else { 1 } } } | Select-Object -First 1 Status,FriendlyName,Problem,ProblemDescription
            } -ErrorAction Stop
        } catch {
            $lastError = $_.Exception.Message
            Start-Sleep -Seconds 5
        }
    }
    throw "等待虚拟机 PowerShell Direct 超时：$lastError"
}

try {
    if (-not $ConfigPath) { $ConfigPath = Join-Path $env:ProgramData 'MuseWindowsVM\config.local.ps1' }
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        $fallback = Join-Path (Split-Path -Parent $PSScriptRoot) 'config.example.ps1'
        if (Test-Path -LiteralPath $fallback) { $ConfigPath = $fallback } else { throw '找不到配置文件。' }
    }
    . $ConfigPath
    $driver = Get-HostNvidiaDriver
    if ($DetectOnly) {
        [ordered]@{
            Success = $true
            GpuName = $driver.GpuName
            DriverVersion = $driver.DriverVersion
            InfName = $driver.InfName
            SourceDirectory = $driver.SourceDirectory
            FileCount = $driver.FileCount
            SizeBytes = $driver.SizeBytes
            Detection = 'Host driver and GPU-PV support detected automatically'
        } | ConvertTo-Json -Compress
        exit 0
    }

    $Credential = Get-GuestCredential
    if ((Get-VM -Name $VmName).State -ne 'Running') { throw '虚拟机必须处于运行状态，才能复制并验证驱动。' }
    $guestDestination = "C:\Windows\System32\HostDriverStore\FileRepository\$($driver.FolderName)"
    $existing = Invoke-Command -VMName $VmName -Credential $Credential -ScriptBlock {
        param($Path)
        $device = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -match 'NVIDIA' } | Sort-Object @{ Expression = { if ($_.Status -eq 'OK') { 0 } else { 1 } } } | Select-Object -First 1
        [pscustomobject]@{
            DriverFolderExists = Test-Path -LiteralPath $Path
            DriverFileExists = Test-Path -LiteralPath (Join-Path $Path 'nvlddmkm.sys')
            Status = $device.Status
            Problem = $device.Problem
            FriendlyName = $device.FriendlyName
        }
    } -ArgumentList $guestDestination -ErrorAction Stop

    if ($VerifyOnly) {
        if (-not $existing.DriverFileExists) { throw '虚拟机 HostDriverStore 中缺少匹配驱动。' }
        if ($existing.Status -ne 'OK' -or [int]$existing.Problem -ne 0) {
            throw "虚拟机 NVIDIA 设备状态异常：Status=$($existing.Status), Problem=$($existing.Problem)。"
        }
        [ordered]@{ Success = $true; GuestDriver = $existing.FriendlyName; Status = $existing.Status; Problem = $existing.Problem; HostDriverStore = 'Verified' } | ConvertTo-Json -Compress
        exit 0
    }

    if ($existing.DriverFileExists -and $existing.Status -eq 'OK' -and [int]$existing.Problem -eq 0 -and -not $ForceCopy) {
        [ordered]@{ Success = $true; Copied = $false; Restarted = $false; Message = '匹配驱动已存在且虚拟机 NVIDIA 状态正常，无需重复复制。' } | ConvertTo-Json -Compress
        exit 0
    }

    $session = New-PSSession -VMName $VmName -Credential $Credential -ErrorAction Stop
    try {
        $free = Invoke-Command -Session $session -ScriptBlock { (Get-PSDrive -Name C).Free }
        $required = [uint64]$driver.SizeBytes + 1GB
        if ([uint64]$free -lt $required) {
            throw "虚拟机可用空间不足：需要至少 $([Math]::Round($required / 1GB, 2))GB，实际 $([Math]::Round($free / 1GB, 2))GB。"
        }
        $stagingRoot = 'C:\ProgramData\MuseWindowsVM\DriverSource'
        Invoke-Command -Session $session -ScriptBlock {
            param($Root)
            New-Item -ItemType Directory -Path $Root -Force | Out-Null
        } -ArgumentList $stagingRoot -ErrorAction Stop
        try {
            Copy-Item -ToSession $session -Path $driver.SourceDirectory -Destination $stagingRoot -Recurse -Force -ErrorAction Stop
        } catch {
            throw "复制 NVIDIA 驱动到虚拟机失败：$($_.Exception.Message)。请检查 PowerShell Direct、虚拟机可用空间和源目录读取权限。"
        }
        $staged = Join-Path $stagingRoot $driver.FolderName
        $copyResult = Invoke-Command -Session $session -ScriptBlock {
            param($Staged, $Destination)
            if (-not (Test-Path -LiteralPath (Join-Path $Staged 'nvlddmkm.sys'))) { throw '暂存目录缺少 nvlddmkm.sys，复制不完整。' }
            $targetParent = Split-Path -Parent $Destination
            New-Item -ItemType Directory -Path $targetParent -Force | Out-Null
            $output = & robocopy.exe $Staged $Destination /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP
            if ($LASTEXITCODE -ge 8) { throw "Robocopy 失败，退出代码 $LASTEXITCODE：$output" }
            if (-not (Test-Path -LiteralPath (Join-Path $Destination 'nvlddmkm.sys'))) { throw 'HostDriverStore 目标目录缺少 nvlddmkm.sys。' }
            $files = Get-ChildItem -LiteralPath $Destination -Recurse -File
            [pscustomobject]@{ Files = $files.Count; Bytes = [uint64](($files | Measure-Object Length -Sum).Sum) }
        } -ArgumentList $staged, $guestDestination -ErrorAction Stop
        Invoke-Command -Session $session -ScriptBlock {
            param($Root)
            Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
        } -ArgumentList $stagingRoot -ErrorAction SilentlyContinue
    } finally {
        Remove-PSSession $session -ErrorAction SilentlyContinue
    }

    $restarted = $false
    if (-not $NoRestart) {
        if (-not $AcceptPowerAction) {
            if (-not [Environment]::UserInteractive -or [Console]::IsInputRedirected) {
                throw '驱动加载需要正常关闭并重新启动虚拟机，但当前未获得用户明确确认，已停止。'
            }
            $answer = Read-Host "接下来会正常关闭并重新启动虚拟机 $VmName 以加载 NVIDIA 驱动；主机不会关机、重启或注销。输入 YES 继续，其他输入取消"
            if ($answer -cne 'YES') {
                throw '用户未同意，虚拟机关机和重新启动已取消；未执行强制关机。'
            }
        }
        Stop-VM -Name $VmName -ErrorAction Stop
        $deadline = (Get-Date).AddMinutes(3)
        while ((Get-VM -Name $VmName).State -ne 'Off' -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
        if ((Get-VM -Name $VmName).State -ne 'Off') { throw '正常关机超时，未执行强制关机。' }
        Start-VM -Name $VmName -ErrorAction Stop | Out-Null
        $restarted = $true
    }
    $guestDisplay = Wait-Guest -GuestCredential $Credential
    if (-not $NoRestart -and ($guestDisplay.Status -ne 'OK' -or [int]$guestDisplay.Problem -ne 0)) {
        throw "驱动已复制，但 NVIDIA 设备未正常启动：Status=$($guestDisplay.Status), Problem=$($guestDisplay.Problem)。请核对主机与客户机驱动版本及 GPU-PV 支持；Code 43 通常表示驱动或虚拟设备不匹配。"
    }
    [ordered]@{
        Success = $true
        Copied = $true
        Restarted = $restarted
        Files = $copyResult.Files
        Bytes = $copyResult.Bytes
        GuestStatus = $guestDisplay.Status
        GuestProblem = $guestDisplay.Problem
        Message = '匹配的主机 NVIDIA 驱动已自动定位并复制到虚拟机 HostDriverStore。'
    } | ConvertTo-Json -Compress
} catch {
    Write-Error $_.Exception.Message -ErrorAction Stop
}
