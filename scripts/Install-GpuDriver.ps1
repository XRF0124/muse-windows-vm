[CmdletBinding()]
param(
    [string]$ConfigPath,
    [System.Management.Automation.PSCredential]$Credential,
    [switch]$DetectOnly,
    [switch]$VerifyOnly,
    [switch]$ForceCopy,
    [switch]$NoRestart,
    [string]$ManifestDirectory,
    # 仅在用户明确同意本次 MuseWindowsVM 关机和重新启动后传入。
    [switch]$AcceptPowerAction
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$commonPath = Join-Path $PSScriptRoot 'Common.ps1'
if (-not (Test-Path -LiteralPath $commonPath)) { throw "找不到公共函数：$commonPath" }
. $commonPath

function Get-HostNvidiaDriver {
    $video = Get-CimInstance Win32_VideoController | Where-Object { $_.Name -match 'NVIDIA' } | Select-Object -First 1
    if (-not $video) { throw '未检测到 NVIDIA 显卡。' }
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
    $files = @(Get-ChildItem -LiteralPath $sourceDirectory -Recurse -File -ErrorAction Stop)
    $virtualGpuInf = Join-Path $sourceDirectory 'nvhvv.inf'
    return [pscustomobject]@{
        GpuName = $video.Name
        DeviceId = $video.PNPDeviceID
        DriverVersion = $video.DriverVersion
        InfName = $signed.InfName
        InfFileName = Split-Path -Leaf $sourceInf
        SourceInf = $sourceInf
        SourceDirectory = $sourceDirectory
        FolderName = Split-Path -Leaf $sourceDirectory
        FileCount = $files.Count
        SizeBytes = [uint64](($files | Measure-Object -Property Length -Sum).Sum)
        VirtualGpuInfExists = Test-Path -LiteralPath $virtualGpuInf
    }
}

function Get-HostNvidiaRuntimeManifest {
    param([string]$DeviceId)
    # Antecedent/Dependent 是 CIM 对象，不能把 Antecedent 当作 WMI 字符串引用比较。
    $associations = @(Get-CimInstance Win32_PNPSignedDriverCIMDataFile -ErrorAction Stop | Where-Object {
        $_.Antecedent.DeviceID -eq $DeviceId
    })
    $associatedPaths = @($associations | ForEach-Object { $_.Dependent.Name } | Where-Object { $_ } | Sort-Object -Unique)
    $windowsRoot = [IO.Path]::GetFullPath($env:SystemRoot).TrimEnd('\')
    $system32Root = Join-Path $windowsRoot 'System32'
    $syswow64Root = Join-Path $windowsRoot 'SysWOW64'
    $driverStoreRoot = Join-Path $system32Root 'DriverStore'
    $runtimePaths = @($associatedPaths | Where-Object {
        $full = [IO.Path]::GetFullPath($_)
        ($full.StartsWith($system32Root + '\', [StringComparison]::OrdinalIgnoreCase) -or
            $full.StartsWith($syswow64Root + '\', [StringComparison]::OrdinalIgnoreCase)) -and
        -not $full.StartsWith($driverStoreRoot + '\', [StringComparison]::OrdinalIgnoreCase) -and
        (Test-Path -LiteralPath $full -PathType Leaf)
    } | Sort-Object -Unique)
    foreach ($critical in @('System32\nvidia-smi.exe', 'System32\nvml.dll')) {
        $path = Join-Path $windowsRoot $critical
        if ((Test-Path -LiteralPath $path -PathType Leaf) -and $path -notin $runtimePaths) { $runtimePaths += $path }
    }
    $runtimePaths = @($runtimePaths | Sort-Object -Unique)
    $runtimeFiles = @($runtimePaths | ForEach-Object {
        $item = Get-Item -LiteralPath $_ -ErrorAction Stop
        [pscustomobject]@{
            RelativeToWindows = $item.FullName.Substring($windowsRoot.Length).TrimStart('\')
            Length = [uint64]$item.Length
            SHA256 = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256 -ErrorAction Stop).Hash
        }
    })
    return [pscustomobject]@{
        AssociatedFileCount = $associatedPaths.Count
        AssociatedFiles = $associatedPaths
        RuntimeFiles = $runtimeFiles
        SizeBytes = [uint64](($runtimeFiles | Measure-Object -Property Length -Sum).Sum)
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
            Invoke-Command -VMName $VmName -Credential $GuestCredential -ScriptBlock { $true } -ErrorAction Stop | Out-Null
            Start-Sleep -Seconds 15
            return
        } catch {
            $lastError = $_.Exception.Message
            Start-Sleep -Seconds 5
        }
    }
    throw "等待虚拟机 PowerShell Direct 超时：$lastError"
}

function Get-GuestGpuState {
    param([System.Management.Automation.PSCredential]$GuestCredential)
    return Invoke-Command -VMName $VmName -Credential $GuestCredential -ScriptBlock {
        $device = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -match 'NVIDIA' } | Select-Object -First 1
        $problem = $null
        if ($device) {
            $problem = Get-PnpDeviceProperty -InstanceId $device.InstanceId -KeyName 'DEVPKEY_Device_ProblemCode' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Data
        }
        $smiPath = Join-Path $env:SystemRoot 'System32\nvidia-smi.exe'
        $smiOutput = $null
        $smiExit = $null
        if (Test-Path -LiteralPath $smiPath) {
            $smiOutput = (& $smiPath 2>&1 | Out-String).Trim()
            $smiExit = $LASTEXITCODE
        }
        Start-Sleep -Seconds 3
        $service = Get-CimInstance Win32_SystemDriver -Filter "Name='nvlddmkm'" -ErrorAction SilentlyContinue
        $vrd = Get-CimInstance Win32_SystemDriver -Filter "Name='VirtualRender'" -ErrorAction SilentlyContinue
        [pscustomobject]@{
            DeviceStatus = $device.Status
            DeviceFriendlyName = $device.FriendlyName
            DeviceProblem = $problem
            ServiceExists = [bool]$service
            ServiceState = $service.State
            ServiceStartMode = $service.StartMode
            ServicePath = $service.PathName
            VirtualRenderState = $vrd.State
            NvidiaSmiExists = Test-Path -LiteralPath $smiPath
            NvidiaSmiExitCode = $smiExit
            NvidiaSmiOutput = $smiOutput
        }
    } -ErrorAction Stop
}

function Test-GuestGpuState {
    param([object]$State)
    $deviceHealthy = $State.DeviceStatus -eq 'OK' -and [int]$State.DeviceProblem -eq 0
    $serviceHealthy = $State.ServiceExists -and $State.ServiceState -eq 'Running'
    $smiHealthy = $State.NvidiaSmiExists -and $State.NvidiaSmiExitCode -eq 0
    return [pscustomobject]@{
        Success = $deviceHealthy -and $serviceHealthy -and $smiHealthy
        DeviceHealthy = $deviceHealthy
        NvlddmkmRunning = $serviceHealthy
        NvidiaSmiHealthy = $smiHealthy
    }
}

try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'GPU-PV 检测和修复需要管理员权限。'
    }
    if (-not $ConfigPath) { $ConfigPath = Join-Path $env:ProgramData 'MuseWindowsVM\config.local.ps1' }
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        $fallback = Join-Path (Split-Path -Parent $PSScriptRoot) 'config.example.ps1'
        if (Test-Path -LiteralPath $fallback) { $ConfigPath = $fallback } else { throw '找不到配置文件。' }
    }
    $invocationOverrides = @{}
    foreach ($key in $PSBoundParameters.Keys) { $invocationOverrides[$key] = $PSBoundParameters[$key] }
    . $ConfigPath
    foreach ($key in $invocationOverrides.Keys) { Set-Variable -Name $key -Value $invocationOverrides[$key] -Scope Local }
    if (-not $ManifestDirectory) { $ManifestDirectory = Join-Path $env:ProgramData 'MuseWindowsVM\GpuManifests' }

    if ($VerifyOnly) {
        $Credential = Get-GuestCredential
        if ((Get-VM -Name $VmName).State -ne 'Running') { throw '虚拟机必须处于运行状态才能验证，脚本不会为验证自动开机。' }
        $state = Get-GuestGpuState -GuestCredential $Credential
        $health = Test-GuestGpuState $state
        if (-not $health.Success) {
            throw "GPU 验收未通过：Device=$($state.DeviceStatus)/Code $($state.DeviceProblem)，nvlddmkm=$($state.ServiceState)，nvidia-smi Exit=$($state.NvidiaSmiExitCode)。"
        }
        [ordered]@{ Success = $true; DriverHealthy = $true; Health = $health; Guest = $state } | ConvertTo-Json -Depth 6 -Compress
        exit 0
    }

    $driver = Get-HostNvidiaDriver
    $runtime = Get-HostNvidiaRuntimeManifest -DeviceId $driver.DeviceId
    New-Item -ItemType Directory -Path $ManifestDirectory -Force | Out-Null
    $driverFiles = @(Get-ChildItem -LiteralPath $driver.SourceDirectory -Recurse -File -ErrorAction Stop | ForEach-Object {
        [pscustomobject]@{
            RelativePath = $_.FullName.Substring($driver.SourceDirectory.TrimEnd('\').Length).TrimStart('\')
            Length = [uint64]$_.Length
            SHA256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256 -ErrorAction Stop).Hash
        }
    })
    $driverManifestPath = Join-Path $ManifestDirectory 'host-nvidia-driver-manifest.json'
    $runtimeManifestPath = Join-Path $ManifestDirectory 'host-nvidia-runtime-manifest.json'
    [pscustomobject]@{
        GpuName = $driver.GpuName; DriverVersion = $driver.DriverVersion; SourceDirectory = $driver.SourceDirectory
        FolderName = $driver.FolderName; InfFileName = $driver.InfFileName; DriverFileCount = $driverFiles.Count; DriverFiles = $driverFiles
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $driverManifestPath -Encoding UTF8
    [pscustomobject]@{
        AssociatedFileCount = $runtime.AssociatedFileCount; AssociatedFiles = $runtime.AssociatedFiles
        RuntimeFileCount = $runtime.RuntimeFiles.Count; RuntimeFiles = $runtime.RuntimeFiles
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $runtimeManifestPath -Encoding UTF8

    if ($DetectOnly) {
        [ordered]@{
            Success = $true
            GpuName = $driver.GpuName
            DriverVersion = $driver.DriverVersion
            InfName = $driver.InfName
            SourceDirectory = $driver.SourceDirectory
            FileCount = $driver.FileCount
            SizeBytes = $driver.SizeBytes
            RuntimeFileCount = $runtime.RuntimeFiles.Count
            RuntimeBytes = $runtime.SizeBytes
            VirtualGpuInfExists = $driver.VirtualGpuInfExists
            HostDriverCopySupported = $true
            Status = 'Supported'
            Detection = '已验证路线：完整驱动目录 + DriverStore 外关联运行库 + PnPUtil + nvlddmkm 服务 + 3GiB/33280MiB MMIO；nvhvv.inf 仅记录，不再作为阻断条件。'
            DriverManifest = $driverManifestPath
            RuntimeManifest = $runtimeManifestPath
        } | ConvertTo-Json -Compress
        exit 0
    }

    $Credential = Get-GuestCredential
    if ((Get-VM -Name $VmName).State -ne 'Running') { throw '虚拟机必须处于运行状态，才能通过 PowerShell Direct 复制并注册驱动。' }
    $guestRoot = 'C:\ProgramData\MuseWindowsVM\GpuRepair'
    $stagedDriver = "$guestRoot\DriverSource\$($driver.FolderName)"
    $session = New-PSSession -VMName $VmName -Credential $Credential -ErrorAction Stop
    try {
        $free = Invoke-Command -Session $session -ScriptBlock { (Get-PSDrive -Name C).Free }
        $required = [uint64]$driver.SizeBytes + [uint64]$runtime.SizeBytes + 2GB
        if ([uint64]$free -lt $required) {
            throw "虚拟机可用空间不足：需要至少 $([Math]::Round($required / 1GB, 2))GB，实际 $([Math]::Round($free / 1GB, 2))GB。"
        }
        $transfer = Copy-MuseDirectoryToGuestWithHash -Session $session -SourceDirectory $driver.SourceDirectory -DestinationDirectory $stagedDriver -MaxAttempts 2
        foreach ($item in $runtime.RuntimeFiles) {
            $sourcePath = Join-Path $env:SystemRoot $item.RelativeToWindows
            $guestPath = Join-Path "$guestRoot\RuntimeSource" $item.RelativeToWindows
            Copy-MuseFileToGuestWithHash -Session $session -SourcePath $sourcePath -DestinationPath $guestPath -MaxAttempts 2 | Out-Null
        }
        $driverJson = ConvertTo-Json -InputObject @($driverFiles) -Depth 4 -Compress
        $runtimeJson = ConvertTo-Json -InputObject @($runtime.RuntimeFiles) -Depth 4 -Compress
        $installResult = Invoke-Command -Session $session -ScriptBlock {
            param($RootPath, $Folder, $InfFileName, [string]$ExpectedDriverJson, [string]$ExpectedRuntimeJson)
            $expectedDriver = @((ConvertFrom-Json -InputObject $ExpectedDriverJson).GetEnumerator())
            $expectedRuntime = @((ConvertFrom-Json -InputObject $ExpectedRuntimeJson).GetEnumerator())
            $staged = Join-Path "$RootPath\DriverSource" $Folder
            $stagedInf = Join-Path $staged $InfFileName
            if (-not (Test-Path -LiteralPath $stagedInf -PathType Leaf)) { throw "暂存 INF 不存在：$stagedInf" }
            foreach ($item in $expectedDriver) {
                $source = Join-Path $staged $item.RelativePath
                if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "暂存驱动缺失：$($item.RelativePath)" }
                if ([uint64](Get-Item -LiteralPath $source).Length -ne [uint64]$item.Length -or
                    (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash -ne $item.SHA256) {
                    throw "暂存驱动长度或 SHA256 不一致：$($item.RelativePath)"
                }
            }
            $hostDestination = Join-Path $env:SystemRoot "System32\HostDriverStore\FileRepository\$Folder"
            New-Item -ItemType Directory -Path (Split-Path -Parent $hostDestination) -Force | Out-Null
            $robocopyOutput = (& robocopy.exe $staged $hostDestination /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP 2>&1 | Out-String).Trim()
            $robocopyExit = $LASTEXITCODE
            if ($robocopyExit -ge 8) { throw "Robocopy 到 HostDriverStore 失败，退出代码 ${robocopyExit}：$robocopyOutput" }
            foreach ($item in $expectedDriver) {
                $target = Join-Path $hostDestination $item.RelativePath
                if (-not (Test-Path -LiteralPath $target -PathType Leaf) -or
                    [uint64](Get-Item -LiteralPath $target).Length -ne [uint64]$item.Length -or
                    (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -ne $item.SHA256) {
                    throw "HostDriverStore 复核失败：$($item.RelativePath)"
                }
            }
            foreach ($item in $expectedRuntime) {
                $source = Join-Path "$RootPath\RuntimeSource" $item.RelativeToWindows
                $destination = Join-Path $env:SystemRoot $item.RelativeToWindows
                if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "暂存运行库缺失：$($item.RelativeToWindows)" }
                if ((Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash -ne $item.SHA256) { throw "暂存运行库哈希不一致：$($item.RelativeToWindows)" }
                New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force | Out-Null
                Copy-Item -LiteralPath $source -Destination $destination -Force -ErrorAction Stop
                if ((Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash -ne $item.SHA256) {
                    throw "运行库目标哈希不一致：$($item.RelativeToWindows)"
                }
            }
            # 不直接覆盖系统 DriverStore；由 PnPUtil 管理驱动包和服务登记。
            $pnpOutput = (& "$env:SystemRoot\System32\pnputil.exe" /add-driver $stagedInf /install 2>&1 | Out-String).Trim()
            $pnpExit = $LASTEXITCODE
            if ($pnpExit -ne 0) { throw "PnPUtil 失败，退出代码 ${pnpExit}：$pnpOutput" }
            $storeDestination = Join-Path $env:SystemRoot "System32\DriverStore\FileRepository\$Folder"
            $service = Get-CimInstance Win32_SystemDriver -Filter "Name='nvlddmkm'" -ErrorAction SilentlyContinue
            $manualServiceCreated = $false
            if (-not $service) {
                $driverBinary = Join-Path $storeDestination 'nvlddmkm.sys'
                if (-not (Test-Path -LiteralPath $driverBinary -PathType Leaf)) { throw "PnPUtil 后 DriverStore 缺少 nvlddmkm.sys：$driverBinary" }
                # 与实测 INF 服务定义一致；Start=2 用于满足重启后 nvlddmkm Running 的验收。
                $serviceKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\nvlddmkm'
                New-Item -Path $serviceKey -Force | Out-Null
                New-ItemProperty -Path $serviceKey -Name 'Type' -PropertyType DWord -Value 1 -Force | Out-Null
                New-ItemProperty -Path $serviceKey -Name 'Start' -PropertyType DWord -Value 2 -Force | Out-Null
                New-ItemProperty -Path $serviceKey -Name 'ErrorControl' -PropertyType DWord -Value 0 -Force | Out-Null
                New-ItemProperty -Path $serviceKey -Name 'Group' -PropertyType String -Value 'Video' -Force | Out-Null
                New-ItemProperty -Path $serviceKey -Name 'ImagePath' -PropertyType String -Value "\SystemRoot\System32\DriverStore\FileRepository\$Folder\nvlddmkm.sys" -Force | Out-Null
                $manualServiceCreated = $true
            } else {
                Set-Service -Name 'nvlddmkm' -StartupType Automatic -ErrorAction Stop
            }
            [pscustomobject]@{
                HostDriverStoreFilesVerified = $expectedDriver.Count
                RuntimeFilesVerified = $expectedRuntime.Count
                RobocopyExitCode = $robocopyExit
                PnpUtilExitCode = $pnpExit
                PnpUtilOutput = $pnpOutput
                ManualServiceCreated = $manualServiceCreated
                ServiceStartup = 'Automatic'
            }
        } -ArgumentList $guestRoot, $driver.FolderName, $driver.InfFileName, $driverJson, $runtimeJson -ErrorAction Stop
    } finally {
        Remove-PSSession $session -ErrorAction SilentlyContinue
    }

    $restarted = $false
    if (-not $NoRestart) {
        if (-not $AcceptPowerAction) {
            if (-not [Environment]::UserInteractive -or [Console]::IsInputRedirected) {
                throw 'GPU-PV 需要关闭并重新启动虚拟机，但当前未获得用户明确确认，已停止。'
            }
            $answer = Read-Host "接下来会关闭并重新启动 $VmName，只操作该测试虚拟机。输入 YES 继续，其他输入取消"
            if ($answer -cne 'YES') { throw '用户未同意，虚拟机关机和重新启动已取消。' }
        }
        try {
            Invoke-Command -VMName $VmName -Credential $Credential -ScriptBlock {
                & "$env:SystemRoot\System32\shutdown.exe" /s /f /t 0 2>&1 | Out-String
            } -ErrorAction Stop | Out-Null
        } catch {
            if ((Get-VM -Name $VmName).State -ne 'Off') { throw "客户机关机命令失败：$($_.Exception.Message)" }
        }
        $deadline = (Get-Date).AddSeconds(120)
        while ((Get-VM -Name $VmName).State -ne 'Off' -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 3 }
        if ((Get-VM -Name $VmName).State -ne 'Off') { throw '客户机正常关机超时；未在主机强制断电。' }
        # 实测根因：默认 128MiB/512MiB MMIO 会使 VirtualRender 以 Code 43 启动失败。
        Set-VM -Name $VmName -GuestControlledCacheTypes $true -LowMemoryMappedIoSpace 3GB -HighMemoryMappedIoSpace 33280MB -ErrorAction Stop
        Start-VM -Name $VmName -ErrorAction Stop | Out-Null
        $restarted = $true
        Wait-Guest -GuestCredential $Credential
    }

    $guestState = Get-GuestGpuState -GuestCredential $Credential
    $health = Test-GuestGpuState $guestState
    $mmio = Get-VM -Name $VmName | Select-Object LowMemoryMappedIoSpace, HighMemoryMappedIoSpace, GuestControlledCacheTypes
    if (-not $NoRestart) {
        if ([uint64]$mmio.LowMemoryMappedIoSpace -ne 3GB -or [uint64]$mmio.HighMemoryMappedIoSpace -ne 33280MB -or -not $mmio.GuestControlledCacheTypes) {
            throw "MMIO 回读不一致：Low=$($mmio.LowMemoryMappedIoSpace), High=$($mmio.HighMemoryMappedIoSpace), Cache=$($mmio.GuestControlledCacheTypes)。"
        }
        if (-not $health.Success) {
            throw "驱动已复制并注册，但 GPU 验收未通过：Device=$($guestState.DeviceStatus)/Code $($guestState.DeviceProblem)，nvlddmkm=$($guestState.ServiceState)，nvidia-smi Exit=$($guestState.NvidiaSmiExitCode)。"
        }
    }
    [ordered]@{
        Success = $true
        Status = if ($NoRestart) { 'PendingRestart' } else { 'DriverHealthy' }
        DriverHealthy = if ($NoRestart) { $false } else { $health.Success }
        Copied = $true
        Restarted = $restarted
        Files = $installResult.HostDriverStoreFilesVerified
        Bytes = $transfer.Bytes
        RuntimeFiles = $installResult.RuntimeFilesVerified
        HashVerified = $true
        PnpUtilExitCode = $installResult.PnpUtilExitCode
        ServiceStartup = $installResult.ServiceStartup
        Mmio = $mmio
        Health = $health
        Guest = $guestState
        DriverManifest = $driverManifestPath
        RuntimeManifest = $runtimeManifestPath
        Message = if ($NoRestart) { '文件已复制校验、INF 和服务已登记；MMIO 将在下次关机配置后生效，当前不能报告 GPU 已解决。' } else { '完整文件、INF、自动服务与 MMIO 已通过重启后的设备、nvlddmkm 和 nvidia-smi 验收。' }
    } | ConvertTo-Json -Depth 7 -Compress
} catch {
    Write-Error $_.Exception.Message -ErrorAction Stop
}
