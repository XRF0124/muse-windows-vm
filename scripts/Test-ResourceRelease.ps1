[CmdletBinding()]
param(
    [string]$ConfigPath,
    [System.Management.Automation.PSCredential]$Credential,
    [switch]$FromConfig,
    [switch]$SkipGuestCheck,
    # 仅在用户刚刚明确同意本次正常关机并重新启动后传入。
    [switch]$AcceptPowerAction
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot 'Common.ps1')

function Wait-VmState {
    param([string]$Name, [string]$State, [int]$TimeoutSeconds)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $vm = Get-VM -Name $Name
        if ($vm.State.ToString() -eq $State) { return $vm }
        Start-Sleep -Seconds 2
    }
    throw "等待虚拟机状态 $State 超时；不会执行强制关机。"
}

function Wait-GuestInformation {
    param([System.Management.Automation.PSCredential]$GuestCredential)
    $deadline = (Get-Date).AddMinutes(4)
    $lastError = $null
    while ((Get-Date) -lt $deadline) {
        try {
            return Invoke-Command -VMName $VmName -Credential $GuestCredential -ScriptBlock {
                $cs = Get-CimInstance Win32_ComputerSystem
                $display = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -match 'NVIDIA' } | Sort-Object @{ Expression = { if ($_.Status -eq 'OK') { 0 } else { 1 } } } | Select-Object -First 1
                $partition = Get-Partition -DriveLetter C -ErrorAction SilentlyContinue
                [pscustomobject]@{
                    LogicalProcessors = [int]$cs.NumberOfLogicalProcessors
                    MemoryBytes = [uint64]$cs.TotalPhysicalMemory
                    NvidiaStatus = $display.Status
                    NvidiaProblem = $display.Problem
                    SystemPartitionBytes = if ($partition) { [uint64]$partition.Size } else { 0 }
                }
            } -ErrorAction Stop
        } catch {
            $lastError = $_.Exception.Message
            Start-Sleep -Seconds 5
        }
    }
    throw "等待客户机信息超时：$lastError"
}

try {
    $powerConsentGranted = [bool]$AcceptPowerAction
    if (-not $ConfigPath) { $ConfigPath = Join-Path $env:ProgramData 'MuseWindowsVM\config.local.ps1' }
    if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "配置文件不存在：$ConfigPath" }
    . $ConfigPath
    $resourceScript = Join-Path $PSScriptRoot 'Configure-Resources.ps1'
    if (-not (Test-Path -LiteralPath $resourceScript)) { throw '找不到 Configure-Resources.ps1。' }
    if (-not $Credential -and $GuestAccountMode -eq 'Blank') {
        $Credential = New-Object System.Management.Automation.PSCredential(".\$GuestUserName", (New-Object System.Security.SecureString))
    }
    if (-not $SkipGuestCheck -and -not $Credential) {
        throw 'Manual 账户模式请通过 -Credential 传入 muse 凭据；不会使用或生成密码文件。'
    }

    $hostCs = Get-CimInstance Win32_ComputerSystem
    $hostLogical = [int]$hostCs.NumberOfLogicalProcessors
    $expectedCpu = if ($CpuCount -gt 0) { $CpuCount } else { [Math]::Max(1, [int][Math]::Floor($hostLogical * $CpuPercent / 100.0)) }
    $expectedGpuVram = [uint64]0
    $expectedGpuQuota = [uint64]0
    if ($GpuPercent -gt 0) {
        $partitionable = Get-MuseNvidiaPartitionableGpu
        $gpuQuota = Get-MuseGpuQuota -PartitionableGpu $partitionable -GpuPercent $GpuPercent
        $expectedGpuVram = $gpuQuota.VramBytes
        $expectedGpuQuota = $gpuQuota.ResourceQuota
    }
    if (-not $powerConsentGranted) {
        if (-not [Environment]::UserInteractive -or [Console]::IsInputRedirected) {
            throw '资源释放测试需要正常关闭并重新启动虚拟机，但当前未获得用户明确确认，已停止；尚未执行任何开机或关机。'
        }
        $answer = Read-Host "测试将按需启动虚拟机，并正常关闭、重新启动虚拟机 $VmName；主机不会关机、重启或注销。输入 YES 继续，其他输入取消"
        if ($answer -cne 'YES') {
            throw '用户未同意，资源释放测试已取消，未执行任何开机、关机或重新启动。'
        }
        $powerConsentGranted = $true
    }

    $vm = Get-VM -Name $VmName -ErrorAction Stop
    if ($vm.State -ne 'Running') {
        & $resourceScript -Action Start -ConfigPath $ConfigPath -FromConfig:$FromConfig -Credential $Credential | Out-Null
        Wait-VmState -Name $VmName -State 'Running' -TimeoutSeconds 120 | Out-Null
    }

    $hostFreeBefore = (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB
    $memoryAssignedBefore = (Get-VM -Name $VmName).MemoryAssigned
    if ($memoryAssignedBefore -le 0) { throw '虚拟机运行中没有已分配内存，无法开始释放测试。' }

    & $resourceScript -Action Stop -ConfigPath $ConfigPath -AcceptPowerAction | Out-Null
    $offVm = Wait-VmState -Name $VmName -State 'Off' -TimeoutSeconds 180
    $offMemoryAssigned = [uint64]$offVm.MemoryAssigned
    $hostFreeAfterStop = (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB
    $memoryReleased = $offMemoryAssigned -eq 0
    $memoryIncrease = [double]($hostFreeAfterStop - $hostFreeBefore) / 1GB
    $hostMemoryReturned = $memoryIncrease -gt ($MemoryGB * 0.70)

    $gpuReleased = $true
    $gpuAvailableAfterStop = $null
    if ($GpuPercent -gt 0) {
        $otherGpuVms = Get-VM | Where-Object {
            $_.Name -ne $VmName -and $_.State -eq 'Running' -and (Get-VMGpuPartitionAdapter -VMName $_.Name -ErrorAction SilentlyContinue)
        }
        if ($otherGpuVms) {
            throw '检测到其他正在运行的 GPU-PV 虚拟机，无法准确验证主机 GPU 是否完全释放。请先正常关闭其他 GPU-PV 虚拟机。'
        }
        $gpuAvailableAfterStop = Get-VMHostPartitionableGpu | Where-Object { $_.Name -match 'VEN_10DE' } | Select-Object -First 1
        $gpuReleased = $gpuAvailableAfterStop.AvailableVRAM -eq $gpuAvailableAfterStop.TotalVRAM -and $gpuAvailableAfterStop.AvailableCompute -eq $gpuAvailableAfterStop.TotalCompute
    }

    if ($FromConfig) {
        & $resourceScript -Action Apply -ConfigPath $ConfigPath -FromConfig | Out-Null
    }
    & $resourceScript -Action Start -ConfigPath $ConfigPath -FromConfig:$FromConfig -Credential $Credential | Out-Null
    Wait-VmState -Name $VmName -State 'Running' -TimeoutSeconds 120 | Out-Null
    $cpu = Get-VMProcessor -VMName $VmName
    $runningVm = Get-VM -Name $VmName
    $gpu = Get-VMGpuPartitionAdapter -VMName $VmName -ErrorAction SilentlyContinue
    $vhd = Get-VMHardDiskDrive -VMName $VmName | Select-Object -First 1 | ForEach-Object { Get-VHD -Path $_.Path }
    $guest = $null
    if (-not $SkipGuestCheck) { $guest = Wait-GuestInformation -GuestCredential $Credential }

    $checks = [ordered]@{
        OffMemoryAssignedZero = $memoryReleased
        HostMemoryReturned = $hostMemoryReturned
        OffGpuResourcesAvailable = $gpuReleased
        RunningAgain = (Get-VM -Name $VmName).State -eq 'Running'
        CpuMatchesConfig = $cpu.Count -eq $expectedCpu -and $cpu.Reserve -eq 0
        FixedMemoryMatchesConfig = -not $runningVm.DynamicMemoryEnabled -and $runningVm.MemoryStartup -eq ([uint64]$MemoryGB * 1GB)
        GpuQuotaMatchesConfig = if ($GpuPercent -eq 0) { -not $gpu } else {
            $gpu -and [uint64]$gpu.MaxPartitionVRAM -eq $expectedGpuVram -and [uint64]$gpu.OptimalPartitionVRAM -eq $expectedGpuVram -and
                [uint64]$gpu.MaxPartitionCompute -eq $expectedGpuQuota -and [uint64]$gpu.MaxPartitionEncode -eq $expectedGpuQuota -and [uint64]$gpu.MaxPartitionDecode -eq $expectedGpuQuota
        }
        DynamicStorageMatchesOrExceedsConfig = $vhd.VhdType -eq 'Dynamic' -and $vhd.Size -ge ([uint64]$StorageGB * 1GB)
        GuestCpuMatches = if ($SkipGuestCheck) { $true } else { $guest.LogicalProcessors -eq $expectedCpu }
        GuestMemoryMatches = if ($SkipGuestCheck) { $true } else { $guest.MemoryBytes -gt ([uint64]$MemoryGB * 1GB - 512MB) }
        GuestNvidiaHealthy = if ($SkipGuestCheck -or $GpuPercent -eq 0) { $true } else { $guest.NvidiaStatus -eq 'OK' -and [int]$guest.NvidiaProblem -eq 0 }
    }
    $failed = @($checks.GetEnumerator() | Where-Object { -not $_.Value } | ForEach-Object Key)
    $result = [ordered]@{
        Success = $failed.Count -eq 0
        Checks = $checks
        FailedChecks = $failed
        ExpectedCpu = $expectedCpu
        ExpectedMemoryGB = $MemoryGB
        ExpectedStorageGB = $StorageGB
        ExpectedGpuPercent = $GpuPercent
        ExpectedGpuVramBytes = $expectedGpuVram
        ExpectedGpuResourceQuota = $expectedGpuQuota
        HostFreeMemoryIncreaseGB = [Math]::Round($memoryIncrease, 2)
        OffMemoryAssigned = $offMemoryAssigned
        OffGpuAvailableVRAM = if ($gpuAvailableAfterStop) { $gpuAvailableAfterStop.AvailableVRAM } else { $null }
        OffGpuTotalVRAM = if ($gpuAvailableAfterStop) { $gpuAvailableAfterStop.TotalVRAM } else { $null }
        FinalState = (Get-VM -Name $VmName).State.ToString()
        Guest = $guest
        Note = '测试执行了一次正常关机和再次开机，未使用 Stop-VM -Force。'
    }
    $result | ConvertTo-Json -Depth 6
    if ($failed.Count -gt 0) { exit 1 }
} catch {
    try {
        if ($powerConsentGranted -and (Get-VM -Name $VmName -ErrorAction SilentlyContinue).State -eq 'Off') {
            & $resourceScript -Action Start -ConfigPath $ConfigPath -Credential $Credential | Out-Null
        }
    } catch { }
    Write-Error $_.Exception.Message -ErrorAction Stop
}
