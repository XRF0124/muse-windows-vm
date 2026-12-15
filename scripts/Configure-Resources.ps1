[CmdletBinding()]
param(
    [string]$ConfigPath,
    [ValidateSet('Get', 'Save', 'Apply', 'Start', 'Stop')]
    [string]$Action = 'Get',
    [int]$CpuPercent = -1,
    [int]$CpuCount = -1,
    [int]$MemoryGB = -1,
    [int]$StorageGB = -1,
    [int]$GpuPercent = -1,
    [string]$SettingsPath,
    [switch]$FromConfig,
    # 仅在用户刚刚通过交互界面明确同意本次电源操作后传入。
    [switch]$AcceptPowerAction,
    [System.Management.Automation.PSCredential]$Credential
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$overrideValues = @{
    CpuPercent = $CpuPercent
    CpuCount = $CpuCount
    MemoryGB = $MemoryGB
    StorageGB = $StorageGB
    GpuPercent = $GpuPercent
}

function Assert-PowerActionConsent {
    param([string]$Description, [switch]$AlreadyAccepted)
    if ($AlreadyAccepted) { return }
    if (-not [Environment]::UserInteractive -or [Console]::IsInputRedirected) {
        throw "$Description。未获得用户明确确认，已取消；请先由用户在交互界面确认。"
    }
    $answer = Read-Host "$Description。主机不会关机、重启或注销。输入 YES 继续，其他输入取消"
    if ($answer -cne 'YES') {
        throw '用户未同意，电源操作已取消，未执行关机、重启或注销。'
    }
}

function Get-PropertyValue {
    param([object]$Object, [string]$Name, [object]$Default)
    if ($null -ne $Object -and $Object.PSObject.Properties.Name -contains $Name) {
        return $Object.$Name
    }
    return $Default
}

function Resolve-ConfigPath {
    param([string]$Path)
    if ($Path) { return $Path }
    $runtime = Join-Path $env:ProgramData 'MuseWindowsVM\config.local.ps1'
    if (Test-Path -LiteralPath $runtime) { return $runtime }
    $example = Join-Path (Split-Path -Parent $PSScriptRoot) 'config.example.ps1'
    if (Test-Path -LiteralPath $example) { return $example }
    throw '找不到配置文件。请通过 -ConfigPath 指定 config.local.ps1。'
}

function Get-NvidiaPartitionableGpu {
    $amd = Get-CimInstance Win32_VideoController | Where-Object {
        $_.PNPDeviceID -match 'VEN_1002' -or $_.Name -match '\bAMD\b|\bRadeon\b'
    }
    if ($amd) {
        throw '检测到 AMD 显卡。当前版本只支持 Intel CPU + NVIDIA GPU-PV，已停止，不会套用 NVIDIA 配置。'
    }
    $gpu = Get-VMHostPartitionableGpu -ErrorAction Stop | Where-Object { $_.Name -match 'VEN_10DE' } | Select-Object -First 1
    if (-not $gpu) {
        throw '未检测到支持 GPU-PV 的 NVIDIA 显卡，或当前驱动不支持 GPU 分区。'
    }
    return $gpu
}

function Resolve-EffectiveCpuCount {
    param([object]$Settings, [int]$HostLogicalProcessors)
    if ([int]$Settings.CpuCount -gt 0) { return [int]$Settings.CpuCount }
    $count = [int][Math]::Floor($HostLogicalProcessors * ([int]$Settings.CpuPercent / 100.0))
    return [Math]::Max(1, $count)
}

function Assert-Settings {
    param([object]$Settings, [int]$HostLogicalProcessors, [double]$HostMemoryGB, [int]$HostMinimumFreeMemoryGB)
    if ([int]$Settings.CpuPercent -lt 1 -or [int]$Settings.CpuPercent -gt 100) {
        throw 'CpuPercent 必须在 1 到 100 之间。'
    }
    if ([int]$Settings.CpuCount -lt 0 -or [int]$Settings.CpuCount -gt $HostLogicalProcessors) {
        throw "CpuCount 必须为 0（自动）或 1 到 $HostLogicalProcessors。"
    }
    $effectiveCpu = Resolve-EffectiveCpuCount -Settings $Settings -HostLogicalProcessors $HostLogicalProcessors
    if ($effectiveCpu -lt 1 -or $effectiveCpu -gt $HostLogicalProcessors) {
        throw '计算后的虚拟机 CPU 数超出主机可用范围。'
    }
    $maximumMemory = [int][Math]::Floor($HostMemoryGB) - $HostMinimumFreeMemoryGB
    if ([int]$Settings.MemoryGB -lt 4 -or [int]$Settings.MemoryGB -gt $maximumMemory) {
        throw "MemoryGB 必须在 4 到 $maximumMemory 之间，并给主机保留至少 $HostMinimumFreeMemoryGB GB。"
    }
    if ([int]$Settings.StorageGB -lt 64 -or [int]$Settings.StorageGB -gt 4096) {
        throw 'StorageGB 必须在 64 到 4096 之间。'
    }
    if ([int]$Settings.GpuPercent -lt 0 -or [int]$Settings.GpuPercent -gt 100) {
        throw 'GpuPercent 必须在 0 到 100 之间；0 表示不分配 GPU-PV。'
    }
    if ([int]$Settings.GpuPercent -gt 0) { Get-NvidiaPartitionableGpu | Out-Null }
}

function Get-ResourceSettings {
    param([switch]$ForceConfig)
    $settings = [pscustomobject][ordered]@{
        CpuPercent = [int]$CpuPercent
        CpuCount = [int]$CpuCount
        MemoryGB = [int]$MemoryGB
        StorageGB = [int]$StorageGB
        GpuPercent = [int]$GpuPercent
    }
    if (-not $ForceConfig -and (Test-Path -LiteralPath $SettingsPath)) {
        $saved = Get-Content -LiteralPath $SettingsPath -Raw | ConvertFrom-Json
        $settings.CpuPercent = [int](Get-PropertyValue $saved 'CpuPercent' $settings.CpuPercent)
        $settings.CpuCount = [int](Get-PropertyValue $saved 'CpuCount' $settings.CpuCount)
        $settings.MemoryGB = [int](Get-PropertyValue $saved 'MemoryGB' $settings.MemoryGB)
        $settings.StorageGB = [int](Get-PropertyValue $saved 'StorageGB' $settings.StorageGB)
        $settings.GpuPercent = [int](Get-PropertyValue $saved 'GpuPercent' $settings.GpuPercent)
    }
    return $settings
}

function Save-ResourceSettings {
    param([object]$Settings)
    $directory = Split-Path -Parent $SettingsPath
    if ($directory) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
    $Settings | ConvertTo-Json -Compress | Set-Content -LiteralPath $SettingsPath -Encoding UTF8
}

function Apply-ResourceSettings {
    param([object]$Settings, [int]$HostLogicalProcessors, [double]$HostMemoryGB)
    if ((Get-VM -Name $VmName).State -ne 'Off') {
        throw '资源配置只能在虚拟机关机后应用。请正常关机，或在控制面板保存后由下次开机自动应用。'
    }
    Assert-Settings -Settings $Settings -HostLogicalProcessors $HostLogicalProcessors -HostMemoryGB $HostMemoryGB -HostMinimumFreeMemoryGB $HostMinimumFreeMemoryGB
    $effectiveCpu = Resolve-EffectiveCpuCount -Settings $Settings -HostLogicalProcessors $HostLogicalProcessors
    Set-VMProcessor -VMName $VmName -Count $effectiveCpu -Reserve 0 -Maximum 100 -RelativeWeight 100 -ErrorAction Stop
    Set-VMMemory -VMName $VmName -DynamicMemoryEnabled $false -StartupBytes ([uint64]$Settings.MemoryGB * 1GB) -ErrorAction Stop
    Set-VM -VMName $VmName -CheckpointType Disabled -AutomaticCheckpointsEnabled $false -ErrorAction Stop

    if ([int]$Settings.GpuPercent -eq 0) {
        if (Get-VMGpuPartitionAdapter -VMName $VmName -ErrorAction SilentlyContinue) {
            Remove-VMGpuPartitionAdapter -VMName $VmName -ErrorAction Stop
        }
    } else {
        if (-not (Get-VMGpuPartitionAdapter -VMName $VmName -ErrorAction SilentlyContinue)) {
            Add-VMGpuPartitionAdapter -VMName $VmName -ErrorAction Stop
        }
        $quota = [uint64]([int]$Settings.GpuPercent * 10000000)
        Set-VMGpuPartitionAdapter -VMName $VmName `
            -MinPartitionVRAM 0 -MaxPartitionVRAM $quota -OptimalPartitionVRAM $quota `
            -MinPartitionEncode 0 -MaxPartitionEncode $quota -OptimalPartitionEncode $quota `
            -MinPartitionDecode 0 -MaxPartitionDecode $quota -OptimalPartitionDecode $quota `
            -MinPartitionCompute 0 -MaxPartitionCompute $quota -OptimalPartitionCompute $quota -ErrorAction Stop
    }

    $disk = Get-VMHardDiskDrive -VMName $VmName | Select-Object -First 1
    if (-not $disk) { throw '虚拟机没有虚拟硬盘，无法验证存储配置。' }
    $vhd = Get-VHD -Path $disk.Path -ErrorAction Stop
    $wantedBytes = [uint64]$Settings.StorageGB * 1GB
    $expanded = $false
    if ($wantedBytes -lt [uint64]$vhd.Size) {
        throw "目标存储为 $($Settings.StorageGB)GB，小于当前虚拟硬盘 $([Math]::Round($vhd.Size / 1GB))GB。为避免数据丢失，不支持自动缩小。"
    }
    if ($wantedBytes -gt [uint64]$vhd.Size) {
        Resize-VHD -Path $disk.Path -SizeBytes $wantedBytes -ErrorAction Stop
        $expanded = $true
    }
    return [pscustomobject]@{
        EffectiveCpuCount = $effectiveCpu
        StorageExpanded = $expanded
        DiskPath = $disk.Path
    }
}

function Get-BlankCredential {
    if ($GuestAccountMode -ne 'Blank') { return $null }
    return New-Object System.Management.Automation.PSCredential(".\$GuestUserName", (New-Object System.Security.SecureString))
}

function Expand-GuestSystemPartition {
    param([System.Management.Automation.PSCredential]$GuestCredential)
    if (-not $GuestCredential) {
        return '虚拟硬盘已扩容；请在虚拟机内使用磁盘管理扩展 C 盘分区。'
    }
    $deadline = (Get-Date).AddMinutes(3)
    $lastError = $null
    while ((Get-Date) -lt $deadline) {
        try {
            Invoke-Command -VMName $VmName -Credential $GuestCredential -ScriptBlock {
                $partition = Get-Partition -DriveLetter C -ErrorAction Stop
                $supported = Get-PartitionSupportedSize -DriveLetter C -ErrorAction Stop
                if ($supported.SizeMax -gt $partition.Size) {
                    Resize-Partition -DriveLetter C -Size $supported.SizeMax -ErrorAction Stop
                }
            } -ErrorAction Stop
            return '虚拟硬盘和虚拟机内 C 盘分区均已扩容。'
        } catch {
            $lastError = $_.Exception.Message
            Start-Sleep -Seconds 5
        }
    }
    return "虚拟硬盘已扩容，但自动扩展 C 盘失败：$lastError。请在虚拟机磁盘管理中手动扩展。"
}

function Write-Result {
    param([object]$Value)
    $Value | ConvertTo-Json -Compress -Depth 5
}

try {
    $ConfigPath = Resolve-ConfigPath -Path $ConfigPath
    if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "配置文件不存在：$ConfigPath" }
    . $ConfigPath
    if (-not $SettingsPath) { $SettingsPath = Join-Path $RuntimeDataPath 'resources.json' }
    $vm = Get-VM -Name $VmName -ErrorAction Stop
    $hostCs = Get-CimInstance Win32_ComputerSystem
    $hostLogical = [int]$hostCs.NumberOfLogicalProcessors
    $hostMemoryGB = [double]$hostCs.TotalPhysicalMemory / 1GB

    if ($Action -eq 'Get') {
        $settings = Get-ResourceSettings -ForceConfig:$FromConfig
        Assert-Settings -Settings $settings -HostLogicalProcessors $hostLogical -HostMemoryGB $hostMemoryGB -HostMinimumFreeMemoryGB $HostMinimumFreeMemoryGB
        $disk = Get-VMHardDiskDrive -VMName $VmName | Select-Object -First 1
        $vhd = if ($disk) { Get-VHD -Path $disk.Path } else { $null }
        $nvidia = Get-CimInstance Win32_VideoController | Where-Object { $_.Name -match 'NVIDIA' } | Select-Object -First 1
        Write-Result ([ordered]@{
            Success = $true
            VmName = $VmName
            State = $vm.State.ToString()
            HostLogicalProcessors = $hostLogical
            HostMemoryGB = [Math]::Round($hostMemoryGB, 1)
            EffectiveCpuCount = Resolve-EffectiveCpuCount -Settings $settings -HostLogicalProcessors $hostLogical
            CpuPercent = [int]$settings.CpuPercent
            CpuCount = [int]$settings.CpuCount
            MemoryGB = [int]$settings.MemoryGB
            StorageGB = [int]$settings.StorageGB
            CurrentStorageGB = if ($vhd) { [Math]::Round($vhd.Size / 1GB) } else { 0 }
            StorageType = if ($vhd) { $vhd.VhdType.ToString() } else { 'Missing' }
            GpuPercent = [int]$settings.GpuPercent
            GpuSupported = [bool]$nvidia
            GpuName = if ($nvidia) { $nvidia.Name } else { '未检测到 NVIDIA 显卡' }
            NvidiaDriverVersion = if ($nvidia) { $nvidia.DriverVersion } else { '' }
            MinimumMemoryGB = 4
            MaximumMemoryGB = [int][Math]::Floor($hostMemoryGB) - $HostMinimumFreeMemoryGB
        })
        exit 0
    }

    if ($Action -eq 'Save') {
        $settings = Get-ResourceSettings
        if ($overrideValues.CpuPercent -ge 0) { $settings.CpuPercent = $overrideValues.CpuPercent }
        if ($overrideValues.CpuCount -ge 0) { $settings.CpuCount = $overrideValues.CpuCount }
        if ($overrideValues.MemoryGB -ge 0) { $settings.MemoryGB = $overrideValues.MemoryGB }
        if ($overrideValues.StorageGB -ge 0) { $settings.StorageGB = $overrideValues.StorageGB }
        if ($overrideValues.GpuPercent -ge 0) { $settings.GpuPercent = $overrideValues.GpuPercent }
        Assert-Settings -Settings $settings -HostLogicalProcessors $hostLogical -HostMemoryGB $hostMemoryGB -HostMinimumFreeMemoryGB $HostMinimumFreeMemoryGB
        $pending = $vm.State -ne 'Off'
        $applied = $null
        if (-not $pending) {
            $applied = Apply-ResourceSettings -Settings $settings -HostLogicalProcessors $hostLogical -HostMemoryGB $hostMemoryGB
        }
        Save-ResourceSettings -Settings $settings
        Write-Result ([ordered]@{
            Success = $true
            Pending = $pending
            Message = if ($pending) { '设置已保存，将在下次开机前自动应用。' } else { '设置已保存并应用。' }
            StorageExpanded = if ($applied) { $applied.StorageExpanded } else { $false }
            EffectiveCpuCount = Resolve-EffectiveCpuCount -Settings $settings -HostLogicalProcessors $hostLogical
        })
        exit 0
    }

    if ($Action -eq 'Apply') {
        $settings = Get-ResourceSettings -ForceConfig:$FromConfig
        $applied = Apply-ResourceSettings -Settings $settings -HostLogicalProcessors $hostLogical -HostMemoryGB $hostMemoryGB
        Save-ResourceSettings -Settings $settings
        Write-Result ([ordered]@{
            Success = $true
            Message = '配置已应用。'
            EffectiveCpuCount = $applied.EffectiveCpuCount
            StorageExpanded = $applied.StorageExpanded
        })
        exit 0
    }

    if ($Action -eq 'Start') {
        $settings = Get-ResourceSettings -ForceConfig:$FromConfig
        if ($FromConfig) { Save-ResourceSettings -Settings $settings }
        $applied = $null
        if ($vm.State -ne 'Running') {
            if ($vm.State -ne 'Off') { throw "虚拟机当前状态为 $($vm.State)，不能安全开机。" }
            $applied = Apply-ResourceSettings -Settings $settings -HostLogicalProcessors $hostLogical -HostMemoryGB $hostMemoryGB
            Start-VM -Name $VmName -ErrorAction Stop | Out-Null
        }
        $deadline = (Get-Date).AddMinutes(2)
        while ((Get-VM -Name $VmName).State -ne 'Running' -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
        if ((Get-VM -Name $VmName).State -ne 'Running') { throw '开机等待超时。' }
        $storageMessage = ''
        if ($applied -and $applied.StorageExpanded) {
            if (-not $Credential) { $Credential = Get-BlankCredential }
            $storageMessage = Expand-GuestSystemPartition -GuestCredential $Credential
        }
        Write-Result ([ordered]@{
            Success = $true
            State = 'Running'
            Message = if ($storageMessage) { "开机完成。$storageMessage" } else { '开机完成，资源配置已生效。' }
        })
        exit 0
    }

    if ($Action -eq 'Stop') {
        if ($vm.State -ne 'Off') {
            Assert-PowerActionConsent -Description "即将正常关闭虚拟机 $VmName" -AlreadyAccepted:$AcceptPowerAction
            Stop-VM -Name $VmName -ErrorAction Stop
        }
        $deadline = (Get-Date).AddMinutes(3)
        while ((Get-VM -Name $VmName).State -ne 'Off' -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
        $vm = Get-VM -Name $VmName
        if ($vm.State -ne 'Off') { throw '正常关机等待超时；未执行强制关机。' }
        $memoryReleased = $vm.MemoryAssigned -eq 0
        $gpuReleased = $true
        if (Get-VMGpuPartitionAdapter -VMName $VmName -ErrorAction SilentlyContinue) {
            $partitionable = Get-VMHostPartitionableGpu | Where-Object { $_.Name -match 'VEN_10DE' } | Select-Object -First 1
            if ($partitionable) {
                $gpuReleased = $partitionable.AvailableVRAM -eq $partitionable.TotalVRAM -and $partitionable.AvailableCompute -eq $partitionable.TotalCompute
            }
        }
        Write-Result ([ordered]@{
            Success = $true
            State = 'Off'
            MemoryReleased = $memoryReleased
            GpuReleased = $gpuReleased
            Message = if ($memoryReleased -and $gpuReleased) { '正常关机完成，内存和 GPU 分区已释放；存储数据已保留。' } else { '虚拟机已正常关机，但资源释放复核未完全通过，请运行验证脚本。' }
        })
        exit 0
    }
} catch {
    Write-Error $_.Exception.Message -ErrorAction Stop
}
