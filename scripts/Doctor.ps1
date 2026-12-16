# MuseWindowsVM 只读诊断（-Stage Doctor）辅助函数。只定义函数，加载时不修改主机或虚拟机。

function New-MuseDoctorCheck {
    param([string]$Scope, [string]$Name, [string]$Status, [string]$Message, [object]$Evidence)
    if ($null -eq $Evidence) { $Evidence = [ordered]@{} }
    return [ordered]@{ Scope = $Scope; Name = $Name; Status = $Status; Message = $Message; Evidence = $Evidence }
}

function Get-MuseFirewallAddressMatch {
    param([object[]]$RemoteAddress, [string]$ExpectedHostAddress)
    $normalized = @()
    foreach ($item in @($RemoteAddress)) {
        if ($null -eq $item) { continue }
        $text = ([string]$item).Trim()
        if (-not $text) { continue }
        $normalized += $text
    }
    $hasHost = [bool]($normalized | Where-Object { $_ -eq $ExpectedHostAddress -or $_ -eq ($ExpectedHostAddress + '/32') })
    $hasTailscale = [bool]($normalized | Where-Object { $_ -eq '100.64.0.0/10' })
    return [pscustomobject]@{ HasHostAddress = $hasHost; HasTailscaleCgnat = $hasTailscale; Normalized = $normalized }
}

function Invoke-MuseDoctorGuestProbe {
    param([string]$VmName, [System.Management.Automation.PSCredential]$Credential, [string]$CommonPath, [int]$TimeoutSeconds = 40)
    # New-PSSession -VMName 参数集不支持 SessionOption/短超时；按既定要求用 Start-Job + Wait-Job -Timeout 兜底。
    $job = Start-Job -ScriptBlock {
        param($TargetVmName, $GuestCredential, $CommonFile)
        $ErrorActionPreference = 'Stop'
        . $CommonFile
        $gpuState = Get-GuestGpuState -GuestCredential $GuestCredential -VmName $TargetVmName -NoDelay
        $snapshot = Invoke-Command -VMName $TargetVmName -Credential $GuestCredential -ScriptBlock {
            $ErrorActionPreference = 'Stop'
            function Read-GuestRegValue {
                param([string]$Path, [string]$Name)
                try {
                    $item = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop
                    return $item.$Name
                } catch { return $null }
            }
            function Get-GuestPowerCfgValue {
                param([string]$SubGroup, [string]$SettingAlias)
                try {
                    $raw = (& powercfg.exe /query SCHEME_CURRENT $SubGroup $SettingAlias 2>&1 | Out-String)
                    $matches = @([regex]::Matches($raw, '0x[0-9a-fA-F]{8}') | ForEach-Object { $_.Value } | Select-Object -Unique)
                    return @($matches)
                } catch { return @() }
            }

            $adapter = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and -not $_.Virtual } | Select-Object -First 1
            if (-not $adapter) { $adapter = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | Select-Object -First 1 }
            $mainAlias = if ($adapter) { [string]$adapter.Name } else { '' }

            $ipAddresses = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object {
                [pscustomobject]@{ InterfaceAlias = [string]$_.InterfaceAlias; IPAddress = [string]$_.IPAddress; PrefixLength = [int]$_.PrefixLength }
            })
            $dhcpInterfaces = @(Get-NetIPInterface -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object {
                [pscustomobject]@{ InterfaceAlias = [string]$_.InterfaceAlias; Dhcp = $_.Dhcp.ToString(); ConnectionState = $_.ConnectionState.ToString() }
            })
            $routes = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | ForEach-Object {
                [pscustomobject]@{ InterfaceAlias = [string]$_.InterfaceAlias; NextHop = [string]$_.NextHop; RouteMetric = [int]$_.RouteMetric }
            })
            $dnsEntries = @(Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object {
                [pscustomobject]@{ InterfaceAlias = [string]$_.InterfaceAlias; ServerAddresses = @($_.ServerAddresses) }
            })

            $resolveOk = $false
            $resolveAddress = ''
            $resolveError = ''
            try {
                $resolved = Resolve-DnsName 'microsoft.com' -Type A -QuickTimeout -ErrorAction Stop | Where-Object { $_.IPAddress } | Select-Object -First 1
                if ($resolved) { $resolveOk = $true; $resolveAddress = [string]$resolved.IPAddress }
                if (-not $resolveOk) { $resolveError = '没有返回 A 记录' }
            } catch { $resolveError = $_.Exception.Message }

            $ruleNames = @('Muse RDP Tailscale only', 'Muse RDP private networks', 'Muse ICMP private networks')
            $firewallRules = @()
            foreach ($ruleName in $ruleNames) {
                foreach ($rule in @(Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
                    $remote = @()
                    try {
                        $remote = @(Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $rule -ErrorAction SilentlyContinue | ForEach-Object { @($_.RemoteAddress) })
                    } catch { }
                    $firewallRules += [pscustomobject]@{
                        DisplayName = [string]$rule.DisplayName
                        Enabled = $rule.Enabled.ToString()
                        Direction = $rule.Direction.ToString()
                        Action = $rule.Action.ToString()
                        RemoteAddress = @($remote)
                    }
                }
            }

            $tailscaleService = Get-Service -Name Tailscale -ErrorAction SilentlyContinue
            $tailscaleExe = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
            if (-not (Test-Path -LiteralPath $tailscaleExe)) { $tailscaleExe = Join-Path ${env:ProgramFiles(x86)} 'Tailscale\tailscale.exe' }
            $tailscaleStatus = $null
            $tailscaleError = ''
            if (Test-Path -LiteralPath $tailscaleExe) {
                try {
                    $rawStatus = (& $tailscaleExe status --json 2>&1 | Out-String).Trim()
                    if ($rawStatus) { $tailscaleStatus = $rawStatus | ConvertFrom-Json }
                } catch { $tailscaleError = $_.Exception.Message }
            }
            $keyExpiryPresent = $false
            $keyExpiry = $null
            $tailscaleIps = @()
            $tailscaleBackend = ''
            $tailscaleOnline = $false
            if ($tailscaleStatus) {
                $tailscaleBackend = [string]$tailscaleStatus.BackendState
                if ($tailscaleStatus.Self) {
                    $tailscaleOnline = [bool]$tailscaleStatus.Self.Online
                    if ($tailscaleStatus.Self.PSObject.Properties.Name -contains 'KeyExpiry') {
                        $keyExpiryPresent = $true
                        $keyExpiry = [string]$tailscaleStatus.Self.KeyExpiry
                    }
                    if ($tailscaleStatus.Self.TailscaleIPs) { $tailscaleIps = @($tailscaleStatus.Self.TailscaleIPs) }
                }
                if (-not $tailscaleIps.Count -and $tailscaleStatus.TailscaleIPs) { $tailscaleIps = @($tailscaleStatus.TailscaleIPs) }
            }

            $rdpServer = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
            $rdpTcp = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp'
            $winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
            $desktopPolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Control Panel\Desktop'
            $desktopUser = 'HKCU:\Control Panel\Desktop'
            $tsPolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
            $wuPolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
            $powerKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Power'

            [pscustomobject]@{
                Computer = [string]$env:COMPUTERNAME
                User = [string]"$env:USERDOMAIN\$env:USERNAME"
                MainAdapterAlias = $mainAlias
                IpAddresses = @($ipAddresses)
                DhcpInterfaces = @($dhcpInterfaces)
                Routes = @($routes)
                DnsEntries = @($dnsEntries)
                ResolveOk = $resolveOk
                ResolveAddress = $resolveAddress
                ResolveError = $resolveError
                fDenyTSConnections = Read-GuestRegValue $rdpServer 'fDenyTSConnections'
                UserAuthentication = Read-GuestRegValue $rdpTcp 'UserAuthentication'
                LimitBlankPasswordUse = Read-GuestRegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' 'LimitBlankPasswordUse'
                AutoAdminLogon = Read-GuestRegValue $winlogon 'AutoAdminLogon'
                DefaultUserName = Read-GuestRegValue $winlogon 'DefaultUserName'
                FirewallRules = @($firewallRules)
                TailscaleServiceExists = [bool]$tailscaleService
                TailscaleServiceStatus = if ($tailscaleService) { $tailscaleService.Status.ToString() } else { '' }
                TailscaleBackendState = $tailscaleBackend
                TailscaleOnline = $tailscaleOnline
                TailscaleKeyExpiryPresent = $keyExpiryPresent
                TailscaleKeyExpiry = $keyExpiry
                TailscaleIPs = @($tailscaleIps)
                TailscaleStatusError = $tailscaleError
                ScreenSaverPolicyActive = Read-GuestRegValue $desktopPolicy 'ScreenSaveActive'
                ScreenSaverUserActive = Read-GuestRegValue $desktopUser 'ScreenSaveActive'
                ScreenSaverUserTimeout = Read-GuestRegValue $desktopUser 'ScreenSaveTimeOut'
                ScreenSaverIsSecure = Read-GuestRegValue $desktopUser 'ScreenSaverIsSecure'
                NoLockScreen = Read-GuestRegValue 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization' 'NoLockScreen'
                RdpPolicyMaxIdleTime = Read-GuestRegValue $tsPolicy 'MaxIdleTime'
                RdpPolicyMaxDisconnectionTime = Read-GuestRegValue $tsPolicy 'MaxDisconnectionTime'
                RdpPolicyMaxConnectionTime = Read-GuestRegValue $tsPolicy 'MaxConnectionTime'
                WuNoAutoRebootWithLoggedOnUsers = Read-GuestRegValue $wuPolicy 'NoAutoRebootWithLoggedOnUsers'
                WuNoAutoUpdate = Read-GuestRegValue $wuPolicy 'NoAutoUpdate'
                HibernateEnabled = Read-GuestRegValue $powerKey 'HibernateEnabled'
                PowerStandbyAc = @(Get-GuestPowerCfgValue 'SUB_SLEEP' 'STANDBYIDLE')
                PowerMonitorAc = @(Get-GuestPowerCfgValue 'SUB_VIDEO' 'VIDEOIDLE')
                PowerDiskAc = @(Get-GuestPowerCfgValue 'SUB_DISK' 'DISKIDLE')
                LockScreenVideoCfg = @(Get-GuestPowerCfgValue 'SUB_VIDEO' 'VIDEOCONLOCK')
                ConsoleLockCfg = @(Get-GuestPowerCfgValue 'SUB_NONE' 'CONSOLELOCK')
            }
        } -ErrorAction Stop
        [pscustomobject]@{ Gpu = $gpuState; Snapshot = $snapshot }
    } -ArgumentList $VmName, $Credential, $CommonPath
    try {
        $completed = Wait-Job -Job $job -Timeout $TimeoutSeconds
        if (-not $completed) { throw "PowerShell Direct 客户机只读检查超时（${TimeoutSeconds}s）。" }
        $result = @(Receive-Job -Job $job -ErrorAction Stop)
        if ($result.Count -eq 0) { throw 'PowerShell Direct 客户机只读检查没有返回结果。' }
        return $result[-1]
    } finally {
        Stop-Job -Job $job -ErrorAction SilentlyContinue
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    }
}

function Get-MuseDoctorReport {
    param([string]$VmName, [object]$NetworkPlan, [object]$ExistingState, [pscredential]$GuestCredential,
        [hashtable]$Config, [string]$SourceRoot, [string]$ReportPath)

    $checks = New-Object System.Collections.Generic.List[object]
    $add = {
        param([string]$Scope, [string]$Name, [string]$Status, [string]$Message, [object]$Evidence)
        if ($null -eq $Evidence) { $Evidence = [ordered]@{} }
        [void]$checks.Add([ordered]@{ Scope = $Scope; Name = $Name; Status = $Status; Message = $Message; Evidence = $Evidence })
    }

    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($isAdmin) { & $add 'Host' 'Administrator' 'OK' '当前以管理员权限运行。' @{ IsAdministrator = $true } }
    else { & $add 'Host' 'Administrator' 'FAIL' '当前不是管理员权限；Hyper-V 与主机网络只读检查可能不可用。' @{ IsAdministrator = $false } }

    $hvReady = $false
    try {
        Import-Module Hyper-V -ErrorAction Stop
        Get-VMHost -ErrorAction Stop | Out-Null
        $hvReady = $true
        & $add 'Host' 'HyperV' 'OK' 'Hyper-V 管理模块和 Get-VMHost 可用（只读检查，未启用可选功能）。' @{ HyperVReady = $true }
    } catch {
        & $add 'Host' 'HyperV' 'FAIL' "Hyper-V 只读检查失败：$($_.Exception.Message)。本阶段不会自动启用功能。" @{ HyperVReady = $false }
    }

    $vm = $null
    $vmOnRepoSwitch = $null
    $nonRepoVm = $false
    $managedNetwork = $false
    $managedBasis = "未找到虚拟机 $VmName，按非仓库托管网络处理。"
    $vmSwitchNames = @()
    $vmGpuPartitionAdapters = @()
    $vmGpuAdapterQueryOk = $false
    $vmGpuAdapterQueryError = ''
    if ($hvReady) {
        try { $vm = Get-VM -Name $VmName -ErrorAction Stop } catch { $vm = $null }
    }
    if (-not $vm) {
        & $add 'Host' 'VM' 'FAIL' "未找到虚拟机：$VmName" @{ VmName = $VmName }
    } else {
        try {
            $vmAdapters = @(Get-VMNetworkAdapter -VMName $VmName -ErrorAction Stop)
            $vmSwitchNames = @($vmAdapters | ForEach-Object { [string]$_.SwitchName } | Where-Object { $_ } | Select-Object -Unique)
            $vmOnRepoSwitch = [bool]($vmAdapters | Where-Object { [string]$_.SwitchName -eq [string]$Config.VmSwitchName })
            $managedNetwork = [bool]$vmOnRepoSwitch
            $vmSwitchDisplay = if ($vmSwitchNames.Count) { $vmSwitchNames -join ', ' } else { '（未连接）' }
            $managedBasis = "虚拟机网卡交换机=$vmSwitchDisplay；配置 VmSwitchName=$([string]$Config.VmSwitchName)；匹配=$($vmOnRepoSwitch.ToString().ToLowerInvariant())。"
        } catch {
            $vmOnRepoSwitch = $null
            $managedNetwork = $null
            $managedBasis = "无法读取虚拟机网卡交换机：$($_.Exception.Message)"
        }
        $nonRepoVm = ($vmOnRepoSwitch -eq $false)
        try {
            $vmGpuPartitionAdapters = @(Get-VMGpuPartitionAdapter -VMName $VmName -ErrorAction Stop)
            $vmGpuAdapterQueryOk = $true
        } catch {
            $vmGpuPartitionAdapters = @()
            $vmGpuAdapterQueryOk = $false
            $vmGpuAdapterQueryError = $_.Exception.Message
        }
        $vmState = $vm.State.ToString()
        $vmStatus = 'OK'
        if ($vmState -notin @('Running', 'Off')) { $vmStatus = 'WARN' }
        & $add 'Host' 'VM' $vmStatus "虚拟机状态=$vmState" @{ Name = $vm.Name; Id = $vm.Id.ToString(); State = $vmState; Path = $vm.Path }

        $logical = [int](Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors
        $expectedCpu = if ([int]$Config.CpuCount -gt 0) { [int]$Config.CpuCount } else { [Math]::Max(1, [int][Math]::Floor($logical * [double]$Config.CpuPercent / 100.0)) }
        $cpuStatus = 'OK'; if ([int]$vm.ProcessorCount -ne $expectedCpu) { $cpuStatus = 'FAIL' }
        & $add 'Host' 'CPU' $cpuStatus "期望 $expectedCpu vCPU，实际 $($vm.ProcessorCount)。" @{ Expected = $expectedCpu; Actual = [int]$vm.ProcessorCount; HostLogicalProcessors = $logical }

        $memoryBytes = [uint64]$vm.MemoryStartup
        $expectedMemoryBytes = [uint64]$Config.MemoryGB * 1GB
        $memoryOk = ((-not [bool]$vm.DynamicMemoryEnabled) -and ($memoryBytes -eq $expectedMemoryBytes))
        $memoryStatus = 'OK'; if (-not $memoryOk) { $memoryStatus = 'FAIL' }
        & $add 'Host' 'FixedMemory' $memoryStatus "固定内存=$([Math]::Round($memoryBytes / 1GB, 2))GB，动态内存=$([bool]$vm.DynamicMemoryEnabled)，期望 $($Config.MemoryGB)GB。" @{ ExpectedGB = [int]$Config.MemoryGB; MemoryStartupBytes = $memoryBytes; MemoryAssignedBytes = [uint64]$vm.MemoryAssigned; DynamicMemoryEnabled = [bool]$vm.DynamicMemoryEnabled }

        $checkpointOk = ($vm.CheckpointType.ToString() -eq 'Disabled') -and (-not [bool]$vm.AutomaticCheckpointsEnabled)
        $checkpointStatus = 'OK'; if (-not $checkpointOk) { $checkpointStatus = 'FAIL' }
        & $add 'Host' 'Checkpoints' $checkpointStatus "CheckpointType=$($vm.CheckpointType)，AutomaticCheckpointsEnabled=$([bool]$vm.AutomaticCheckpointsEnabled)。" @{ CheckpointType = $vm.CheckpointType.ToString(); AutomaticCheckpointsEnabled = [bool]$vm.AutomaticCheckpointsEnabled }

        $startAction = $vm.AutomaticStartAction.ToString()
        $stopAction = $vm.AutomaticStopAction.ToString()
        $actionStatus = 'OK'
        if ($stopAction -ne 'ShutDown' -or $startAction -ne 'Nothing') { $actionStatus = 'WARN' }
        & $add 'Host' 'AutomaticStartStopAction' $actionStatus "AutomaticStartAction=$startAction，AutomaticStopAction=$stopAction。" @{ AutomaticStartAction = $startAction; AutomaticStopAction = $stopAction }

        if ([int]$Config.GpuPercent -eq 0) {
            & $add 'Host' 'GpuPartitionQuota' 'SKIP' '配置 GpuPercent=0，不检查 GPU 分区。' @{ GpuPercent = 0 }
        } else {
            try {
                if (-not $vmGpuAdapterQueryOk) { throw "读取 GPU 分区适配器失败：$vmGpuAdapterQueryError" }
                $partitionable = Get-MuseNvidiaPartitionableGpu
                $quota = Get-MuseGpuQuota -PartitionableGpu $partitionable -GpuPercent ([int]$Config.GpuPercent)
                $adapter = $vmGpuPartitionAdapters | Select-Object -First 1
                if (-not $adapter) {
                    & $add 'Host' 'GpuPartitionQuota' 'FAIL' '未找到 GPU 分区适配器。' @{ GpuPercent = [int]$Config.GpuPercent; PartitionAdapterCount = [int]$vmGpuPartitionAdapters.Count }
                } else {
                    $mismatches = @()
                    foreach ($resource in @('VRAM', 'Encode', 'Decode', 'Compute')) {
                        $expected = if ($resource -eq 'VRAM') { [uint64]$quota.VramBytes } else { [uint64]$quota.ResourceQuota }
                        $minimum = Get-MusePropertyValue $adapter "MinPartition$resource" $null
                        $maximum = Get-MusePropertyValue $adapter "MaxPartition$resource" $null
                        $optimal = Get-MusePropertyValue $adapter "OptimalPartition$resource" $null
                        if ($null -eq $minimum -or [uint64]$minimum -ne 0 -or $null -eq $maximum -or [uint64]$maximum -ne $expected -or $null -eq $optimal -or [uint64]$optimal -ne $expected) {
                            $mismatches += "$resource(Min=$minimum,Optimal=$optimal,Max=$maximum,期望$expected)"
                        }
                    }
                    $gpuStatus = 'OK'; if ($mismatches.Count -gt 0) { $gpuStatus = 'FAIL' }
                    & $add 'Host' 'GpuPartitionQuota' $gpuStatus $(if ($mismatches.Count) { "GPU 配额不一致：$($mismatches -join '; ')" } else { 'GPU 分区配额与配置一致。' }) @{ GpuPercent = [int]$Config.GpuPercent; ExpectedVramBytes = [uint64]$quota.VramBytes; ExpectedResourceQuota = [uint64]$quota.ResourceQuota; Mismatches = $mismatches }
                }
            } catch {
                & $add 'Host' 'GpuPartitionQuota' 'FAIL' "GPU 分区/配额只读检查失败：$($_.Exception.Message)" @{ Error = $_.Exception.Message }
            }
        }

        $lowMmio = [uint64](Get-MusePropertyValue $vm 'LowMemoryMappedIoSpace' 0)
        $highMmio = [uint64](Get-MusePropertyValue $vm 'HighMemoryMappedIoSpace' 0)
        $cacheTypes = [bool](Get-MusePropertyValue $vm 'GuestControlledCacheTypes' $false)
        $mmioOk = ($lowMmio -eq 3GB -and $highMmio -eq 33280MB -and $cacheTypes)
        $mmioStatus = 'OK'; if (-not $mmioOk) { $mmioStatus = 'FAIL' }
        & $add 'Host' 'MMIO' $mmioStatus "Low=$lowMmio，High=$highMmio，GuestControlledCacheTypes=$cacheTypes；期望 3GB/33280MB/true。" @{ LowMemoryMappedIoSpace = $lowMmio; HighMemoryMappedIoSpace = $highMmio; GuestControlledCacheTypes = $cacheTypes }
    }

    try {
        $netReport = Get-MuseNetworkConflictReport -NetworkPlan $NetworkPlan -VmSwitchName ([string]$Config.VmSwitchName) -NatName ([string]$Config.NatName)
        $netConflictStatus = 'OK'; if (-not $netReport.Ok) { $netConflictStatus = 'FAIL' }
        & $add 'Host' 'NetworkConflict' $netConflictStatus $(if ($netReport.Ok) { '主机网卡与 NetNat 未发现与配置 NAT 网段重叠。' } else { ($netReport.Conflicts -join '；') }) $netReport
    } catch {
        & $add 'Host' 'NetworkConflict' 'FAIL' "网络冲突只读检查失败：$($_.Exception.Message)" @{ Error = $_.Exception.Message }
    }
    try {
        $switch = Get-VMSwitch -Name ([string]$Config.VmSwitchName) -ErrorAction SilentlyContinue
        $nat = Get-NetNat -Name ([string]$Config.NatName) -ErrorAction SilentlyContinue
        $hostAddress = Get-NetIPAddress -InterfaceAlias ("vEthernet ($($Config.VmSwitchName))") -AddressFamily IPv4 -IPAddress ([string]$NetworkPlan.HostAddress) -ErrorAction SilentlyContinue
        $netConfigured = ([bool]$switch -and $switch.SwitchType -eq 'Internal' -and [bool]$nat -and [string]$nat.InternalIPInterfaceAddressPrefix -eq [string]$NetworkPlan.NatPrefix -and [bool]$hostAddress)
        $netConfiguredStatus = 'OK'; if (-not $netConfigured) { $netConfiguredStatus = 'FAIL' }
        $netConfiguredMessage = if ($netConfigured) { '交换机、NAT 和主机私有地址存在且与配置一致。' } else { "网络配置不完整：Switch=$([bool]$switch)，SwitchType=$(if ($switch) { $switch.SwitchType } else { '' })，Nat=$([bool]$nat)，NatPrefix=$(if ($nat) { $nat.InternalIPInterfaceAddressPrefix } else { '' })，HostAddress=$([bool]$hostAddress)。" }
        if ($nonRepoVm) {
            $netConfiguredStatus = 'SKIP'
            $vmSwitchDisplay = if ($vmSwitchNames.Count) { $vmSwitchNames -join ', ' } else { '（未连接或无法读取）' }
            $netConfiguredMessage = "非本仓库托管网络：虚拟机网卡连接到 $vmSwitchDisplay，不是配置的仓库交换机 $([string]$Config.VmSwitchName)；跳过仓库专用网络配置检查（只读观测：Switch=$([bool]$switch)，Nat=$([bool]$nat)，HostAddress=$([bool]$hostAddress)）。"
        }
        & $add 'Host' 'NetworkConfiguration' $netConfiguredStatus $netConfiguredMessage @{ VmSwitchName = [string]$Config.VmSwitchName; VmSwitchNames = @($vmSwitchNames); RepoManagedNetwork = $managedNetwork; SwitchType = if ($switch) { $switch.SwitchType.ToString() } else { '' }; NatName = [string]$Config.NatName; NatPrefix = if ($nat) { [string]$nat.InternalIPInterfaceAddressPrefix } else { '' }; ExpectedNatPrefix = [string]$NetworkPlan.NatPrefix; HostAddress = [string]$NetworkPlan.HostAddress; HostAddressExists = [bool]$hostAddress }
    } catch {
        & $add 'Host' 'NetworkConfiguration' 'FAIL' "网络配置只读检查失败：$($_.Exception.Message)" @{ Error = $_.Exception.Message }
    }

    if ([int]$Config.GpuPercent -eq 0) {
        & $add 'Host' 'DriverVersion' 'SKIP' '配置 GpuPercent=0，不检查主机驱动版本。' @{ GpuPercent = 0 }
    } else {
        $stateDriverVersion = [string](Get-MusePropertyValue $ExistingState 'HostDriverVersion' '')
        $stateDriverFolder = [string](Get-MusePropertyValue $ExistingState 'HostDriverFolder' '')
        $hostDriver = $null
        $hostDriverError = ''
        try { $hostDriver = Get-MuseHostNvidiaDriver } catch { $hostDriverError = $_.Exception.Message }
        if (-not $ExistingState) {
            & $add 'Host' 'DriverVersion' 'WARN' '未找到 deployment-state.json，无法对比 HostDriverVersion/HostDriverFolder；这是警告不是失败。' @{ StatePresent = $false; HostDriverVersion = if ($hostDriver) { $hostDriver.DriverVersion } else { $null }; HostDriverFolder = if ($hostDriver) { $hostDriver.FolderName } else { $null }; HostDetectError = $hostDriverError }
        } elseif (-not $stateDriverVersion -or -not $stateDriverFolder) {
            & $add 'Host' 'DriverVersion' 'WARN' '旧状态缺少 HostDriverVersion 或 HostDriverFolder；需要重新完成一次 GPU 安装阶段才会写入。' @{ StatePresent = $true; StateHostDriverVersion = $stateDriverVersion; StateHostDriverFolder = $stateDriverFolder; CurrentHostDriverVersion = if ($hostDriver) { $hostDriver.DriverVersion } else { $null }; CurrentHostDriverFolder = if ($hostDriver) { $hostDriver.FolderName } else { $null }; HostDetectError = $hostDriverError }
        } elseif ($hostDriverError) {
            & $add 'Host' 'DriverVersion' 'FAIL' "无法读取当前主机 NVIDIA 驱动：$hostDriverError" @{ StateHostDriverVersion = $stateDriverVersion; StateHostDriverFolder = $stateDriverFolder; Error = $hostDriverError }
        } else {
            $driverMatch = ($stateDriverVersion -eq $hostDriver.DriverVersion -and $stateDriverFolder -eq $hostDriver.FolderName)
            $driverStatus = 'OK'; if (-not $driverMatch) { $driverStatus = 'WARN' }
            & $add 'Host' 'DriverVersion' $driverStatus $(if ($driverMatch) { '状态记录的主机驱动版本与当前驱动一致。' } else { '状态记录的主机驱动版本与当前驱动不一致（警告）。' }) @{ StateHostDriverVersion = $stateDriverVersion; StateHostDriverFolder = $stateDriverFolder; CurrentHostDriverVersion = $hostDriver.DriverVersion; CurrentHostDriverFolder = $hostDriver.FolderName }
        }
    }

    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $freeMemoryGB = [Math]::Round([double]$os.FreePhysicalMemory / 1048576.0, 2)
        $reserveGB = [double]$Config.HostMinimumFreeMemoryGB
        $memStatus = 'OK'; if ($freeMemoryGB -lt $reserveGB) { $memStatus = 'WARN' }
        & $add 'Host' 'FreeMemory' $memStatus "主机空闲内存 $freeMemoryGB GB，配置保留 $reserveGB GB。" @{ FreeGB = $freeMemoryGB; ReserveGB = $reserveGB }
    } catch {
        & $add 'Host' 'FreeMemory' 'FAIL' "读取主机空闲内存失败：$($_.Exception.Message)" @{ Error = $_.Exception.Message }
    }
    try {
        $driveLetter = (Split-Path -Qualifier ([string]$Config.VmStoragePath)).TrimEnd(':')
        $drive = Get-PSDrive -Name $driveLetter -ErrorAction Stop
        $freeDiskGB = [Math]::Round([double]$drive.Free / 1GB, 2)
        $diskStatus = 'OK'; if ($freeDiskGB -lt 5) { $diskStatus = 'WARN' }
        & $add 'Host' 'FreeDisk' $diskStatus "存储盘 ${driveLetter}: 空闲 $freeDiskGB GB（低于 5GB 报 WARN）。" @{ Drive = $driveLetter; FreeGB = $freeDiskGB; WarnBelowGB = 5 }
    } catch {
        & $add 'Host' 'FreeDisk' 'FAIL' "读取存储盘空间失败：$($_.Exception.Message)" @{ Error = $_.Exception.Message }
    }

    $guestReason = ''
    $guestCred = $GuestCredential
    if (-not $vm) {
        $guestReason = '未找到虚拟机，客户机检查 SKIP。'
    } elseif ($vm.State.ToString() -ne 'Running') {
        $guestReason = "虚拟机状态=$($vm.State)，未等待、未开机；客户机检查 SKIP。"
    } elseif (-not $guestCred) {
        if (-not $ExistingState) {
            $guestReason = '没有 deployment-state.json，且未传 -GuestCredential；客户机检查 SKIP。'
        } else {
            $storedPassword = Get-MusePropertyValue $ExistingState 'GuestPassword' $null
            if ($null -eq $storedPassword) {
                $guestReason = '状态未保存 Windows 密码（Manual 模式），请传 -GuestCredential；客户机检查 SKIP。'
            } else {
                $storedMode = [string](Get-MusePropertyValue $ExistingState 'GuestAccountMode' ([string]$Config.GuestAccountMode))
                $storedUserName = [string](Get-MusePropertyValue $ExistingState 'GuestUserName' ([string]$Config.GuestUserName))
                try {
                    $guestCred = New-MuseInitialGuestCredential -Mode $storedMode -UserName $storedUserName -Password ([string]$storedPassword)
                } catch {
                    $guestReason = "无法从 deployment-state.json 构造凭据：$($_.Exception.Message)；请传 -GuestCredential。客户机检查 SKIP。"
                }
            }
        }
    }
    if ($guestReason) {
        & $add 'Guest' 'GuestAccess' 'SKIP' $guestReason @{ VmState = if ($vm) { $vm.State.ToString() } else { 'NotFound' }; CredentialProvided = [bool]$GuestCredential; StatePresent = [bool]$ExistingState }
    } else {
        try {
            $commonPath = Join-Path $SourceRoot 'scripts\Common.ps1'
            $probe = Invoke-MuseDoctorGuestProbe -VmName $VmName -Credential $guestCred -CommonPath $commonPath -TimeoutSeconds 40
            $snap = $probe.Snapshot
            $gpuState = $probe.Gpu
            $gpuHealth = Test-GuestGpuState $gpuState

            $mainAlias = [string]$snap.MainAdapterAlias
            $mainIps = @($snap.IpAddresses | Where-Object { $_.InterfaceAlias -eq $mainAlias })
            $ipMatch = [bool]($mainIps | Where-Object { $_.IPAddress -eq [string]$NetworkPlan.GuestAddress -and [int]$_.PrefixLength -eq [int]$NetworkPlan.PrefixLength })
            $mainDhcp = $snap.DhcpInterfaces | Where-Object { $_.InterfaceAlias -eq $mainAlias } | Select-Object -First 1
            $dhcpDisabled = ([bool]$mainDhcp -and [string]$mainDhcp.Dhcp -eq 'Disabled')
            $staticStatus = 'OK'; if (-not ($ipMatch -and $dhcpDisabled)) { $staticStatus = 'FAIL' }
            $staticActual = (($mainIps | ForEach-Object { "$($_.IPAddress)/$($_.PrefixLength)" }) -join ', ')
            $staticMessage = "主网卡=$mainAlias，期望 $($NetworkPlan.GuestAddress)/$($NetworkPlan.PrefixLength)，DHCP期望 Disabled。"
            if ($nonRepoVm) {
                $staticStatus = 'SKIP'
                $staticMessage = "非本仓库托管网络，跳过仓库静态 IP 检查；实际主网卡=$mainAlias，地址=$staticActual，DHCP=$(if ($mainDhcp) { [string]$mainDhcp.Dhcp } else { '' })。"
            }
            & $add 'Guest' 'StaticIP' $staticStatus $staticMessage @{ MainAdapterAlias = $mainAlias; ExpectedAddress = [string]$NetworkPlan.GuestAddress; ExpectedPrefixLength = [int]$NetworkPlan.PrefixLength; IpAddresses = @($mainIps); Dhcp = if ($mainDhcp) { [string]$mainDhcp.Dhcp } else { '' }; RepoManagedNetwork = $managedNetwork }

            $defaultRoute = @($snap.Routes | Where-Object { $_.InterfaceAlias -eq $mainAlias -and $_.NextHop -eq [string]$NetworkPlan.HostAddress }) | Select-Object -First 1
            $routeStatus = 'OK'; if (-not $defaultRoute) { $routeStatus = 'FAIL' }
            $routeMessage = "默认路由期望经 $($NetworkPlan.HostAddress)。"
            if ($nonRepoVm) {
                $routeStatus = 'SKIP'
                $routeMessage = "非本仓库托管网络，跳过仓库默认路由检查；实际默认路由=$((@($snap.Routes | ForEach-Object { "$($_.InterfaceAlias)->$($_.NextHop)" })) -join ', ')。"
            }
            & $add 'Guest' 'DefaultRoute' $routeStatus $routeMessage @{ Routes = @($snap.Routes); ExpectedNextHop = [string]$NetworkPlan.HostAddress; MainAdapterAlias = $mainAlias; RepoManagedNetwork = $managedNetwork }

            $dnsEntry = $snap.DnsEntries | Where-Object { $_.InterfaceAlias -eq $mainAlias } | Select-Object -First 1
            $actualDns = if ($dnsEntry) { @($dnsEntry.ServerAddresses | ForEach-Object { [string]$_ }) } else { @() }
            $expectedDns = @($NetworkPlan.DnsServers | ForEach-Object { [string]$_ })
            $dnsMatch = ((@($actualDns | Sort-Object) -join ',') -eq (@($expectedDns | Sort-Object) -join ','))
            $dnsStatus = 'OK'; if (-not $dnsMatch) { $dnsStatus = 'FAIL' }
            $dnsMessage = "主网卡 DNS 期望 $($expectedDns -join ', ')，实际 $($actualDns -join ', ')。"
            if ($nonRepoVm) {
                $dnsStatus = 'SKIP'
                $dnsMessage = "非本仓库托管网络，跳过仓库 DNS 配置检查；实际主网卡 DNS=$($actualDns -join ', ')。"
            }
            & $add 'Guest' 'DnsConfigured' $dnsStatus $dnsMessage @{ MainAdapterAlias = $mainAlias; Expected = $expectedDns; Actual = $actualDns; RepoManagedNetwork = $managedNetwork }

            $resolveStatus = 'OK'; if (-not [bool]$snap.ResolveOk) { $resolveStatus = 'FAIL' }
            & $add 'Guest' 'DnsResolution' $resolveStatus $(if ($snap.ResolveOk) { "Resolve-DnsName 解析成功：$($snap.ResolveAddress)" } else { "Resolve-DnsName 解析失败：$($snap.ResolveError)" }) @{ ResolveOk = [bool]$snap.ResolveOk; Address = [string]$snap.ResolveAddress; Error = [string]$snap.ResolveError }

            $effectiveMode = [string](Get-MusePropertyValue $ExistingState 'GuestAccountMode' ([string]$Config.GuestAccountMode))
            $statePassword = Get-MusePropertyValue $ExistingState 'GuestPassword' $null
            $blankMode = ($effectiveMode -eq 'Blank') -and (
                ($null -ne $statePassword -and [string]::IsNullOrEmpty([string]$statePassword)) -or
                ($null -eq $statePassword -and [string]::IsNullOrEmpty([string]$Config.GuestPassword))
            )
            $expectedNla = 1; if ($blankMode) { $expectedNla = 0 }
            $actualNla = Get-MusePropertyValue $snap 'UserAuthentication' $null
            $nlaStatus = 'OK'
            if ($null -eq $actualNla -or [int]$actualNla -ne $expectedNla) { $nlaStatus = 'FAIL' }
            & $add 'Guest' 'UserAuthentication' $nlaStatus "期望 UserAuthentication=$expectedNla（Blank空密码=0，非Blank=1），实际=$actualNla。" @{ Expected = $expectedNla; Actual = $actualNla; EffectiveGuestAccountMode = $effectiveMode; BlankPassword = $blankMode }

            $expectedBlankLimit = 1; if ($blankMode) { $expectedBlankLimit = 0 }
            $actualDeny = Get-MusePropertyValue $snap 'fDenyTSConnections' $null
            $denyStatus = 'OK'; if ($null -eq $actualDeny -or [int]$actualDeny -ne 0) { $denyStatus = 'FAIL' }
            & $add 'Guest' 'fDenyTSConnections' $denyStatus "期望 fDenyTSConnections=0，实际=$actualDeny。" @{ Expected = 0; Actual = $actualDeny }

            $actualBlankLimit = Get-MusePropertyValue $snap 'LimitBlankPasswordUse' $null
            $blankLimitStatus = 'OK'; if ($null -eq $actualBlankLimit -or [int]$actualBlankLimit -ne $expectedBlankLimit) { $blankLimitStatus = 'FAIL' }
            & $add 'Guest' 'LimitBlankPasswordUse' $blankLimitStatus "期望 LimitBlankPasswordUse=$expectedBlankLimit，实际=$actualBlankLimit。" @{ Expected = $expectedBlankLimit; Actual = $actualBlankLimit }

            $expectedRuleNames = @('Muse RDP private networks', 'Muse ICMP private networks')
            $oldRules = @($snap.FirewallRules | Where-Object { $_.DisplayName -eq 'Muse RDP Tailscale only' })
            $rdpRules = @($snap.FirewallRules | Where-Object { $_.DisplayName -eq 'Muse RDP private networks' })
            $icmpRules = @($snap.FirewallRules | Where-Object { $_.DisplayName -eq 'Muse ICMP private networks' })
            $rdpMatch = $false; $icmpMatch = $false
            if ($rdpRules.Count -eq 1) {
                $rdpAddr = Get-MuseFirewallAddressMatch -RemoteAddress @($rdpRules[0].RemoteAddress) -ExpectedHostAddress ([string]$NetworkPlan.HostAddress)
                $rdpMatch = ($rdpRules[0].Enabled -eq 'True' -and $rdpRules[0].Direction -eq 'Inbound' -and $rdpRules[0].Action -eq 'Allow' -and $rdpAddr.HasHostAddress -and $rdpAddr.HasTailscaleCgnat)
            }
            if ($icmpRules.Count -eq 1) {
                $icmpAddr = Get-MuseFirewallAddressMatch -RemoteAddress @($icmpRules[0].RemoteAddress) -ExpectedHostAddress ([string]$NetworkPlan.HostAddress)
                $icmpMatch = ($icmpRules[0].Enabled -eq 'True' -and $icmpRules[0].Direction -eq 'Inbound' -and $icmpRules[0].Action -eq 'Allow' -and $icmpAddr.HasHostAddress -and $icmpAddr.HasTailscaleCgnat)
            }
            $firewallOk = ($rdpMatch -and $icmpMatch -and $oldRules.Count -eq 0)
            $firewallStatus = 'OK'; if (-not $firewallOk) { $firewallStatus = 'FAIL' }
            $firewallMessage = if ($firewallOk) { '预期规则存在，范围包含主机私有地址与 Tailscale CGNAT 网段，旧规则已清理。' } else { "规则异常：RDP期望=$rdpMatch，ICMP期望=$icmpMatch，旧规则数=$($oldRules.Count)。" }
            if ($nonRepoVm) {
                $firewallStatus = 'SKIP'
                $firewallMessage = "非本仓库托管网络，跳过仓库防火墙规则检查（只读观测：RDP期望=$rdpMatch，ICMP期望=$icmpMatch，旧规则数=$($oldRules.Count)）。"
            }
            & $add 'Guest' 'FirewallRules' $firewallStatus $firewallMessage @{ ExpectedRuleNames = $expectedRuleNames; Rules = @($snap.FirewallRules); LegacyRuleCount = $oldRules.Count; RdpMatch = $rdpMatch; IcmpMatch = $icmpMatch; RepoManagedNetwork = $managedNetwork }

            $expectedAutoLogon = ($effectiveMode -eq 'Blank' -and [bool]$Config.EnableAutoLogon)
            $autoLogonActual = [string](Get-MusePropertyValue $snap 'AutoAdminLogon' '')
            $autoUserName = [string](Get-MusePropertyValue $snap 'DefaultUserName' '')
            $expectedUserName = [string](Get-MusePropertyValue $ExistingState 'GuestUserName' ([string]$Config.GuestUserName))
            $autoLogonOk = $false
            if ($expectedAutoLogon) { $autoLogonOk = ($autoLogonActual -eq '1' -and $autoUserName -eq $expectedUserName) }
            else { $autoLogonOk = ($autoLogonActual -ne '1') }
            $autoLogonStatus = 'OK'; if (-not $autoLogonOk) { $autoLogonStatus = 'FAIL' }
            & $add 'Guest' 'AutoAdminLogon' $autoLogonStatus "期望 AutoAdminLogon=$expectedAutoLogon（用户 $expectedUserName），实际 AutoAdminLogon=$autoLogonActual，DefaultUserName=$autoUserName。" @{ ExpectedEnabled = $expectedAutoLogon; AutoAdminLogon = $autoLogonActual; DefaultUserName = $autoUserName; ExpectedUserName = $expectedUserName }

            if ([int]$Config.GpuPercent -eq 0) {
                & $add 'Guest' 'GpuDevice' 'SKIP' '配置 GpuPercent=0，不检查客户机 GPU。' @{ GpuPercent = 0 }
            } else {
                $gpuSkipNoAdapter = ($vmGpuAdapterQueryOk -and $vmGpuPartitionAdapters.Count -eq 0)
                $gpuAdapterEvidence = @{ GpuPartitionAdapterCount = [int]$vmGpuPartitionAdapters.Count; GpuPartitionAdapterQueryOk = [bool]$vmGpuAdapterQueryOk; GpuPartitionAdapterQueryError = [string]$vmGpuAdapterQueryError }
                $gpuSkipSuffix = if ($gpuSkipNoAdapter) { '虚拟机没有 GPU 分区适配器（Get-VMGpuPartitionAdapter 返回 0 项），跳过客户机 GPU 驱动检查。' } else { '' }

                $deviceStatus = 'OK'; if (-not [bool]$gpuHealth.DeviceHealthy) { $deviceStatus = 'FAIL' }
                $deviceMessage = "NVIDIA 设备=$($gpuState.DeviceFriendlyName)，Status=$($gpuState.DeviceStatus)，ProblemCode=$($gpuState.DeviceProblem)。"
                if ($gpuSkipNoAdapter) {
                    $deviceStatus = 'SKIP'
                    $deviceMessage = "$gpuSkipSuffix（只读观测：设备=$($gpuState.DeviceFriendlyName)，Status=$($gpuState.DeviceStatus)，ProblemCode=$($gpuState.DeviceProblem)）。"
                }
                $deviceEvidence = @{ DeviceFriendlyName = $gpuState.DeviceFriendlyName; DeviceStatus = $gpuState.DeviceStatus; DeviceProblem = $gpuState.DeviceProblem; DeviceHealthy = [bool]$gpuHealth.DeviceHealthy }
                foreach ($key in $gpuAdapterEvidence.Keys) { $deviceEvidence[$key] = $gpuAdapterEvidence[$key] }
                & $add 'Guest' 'GpuDevice' $deviceStatus $deviceMessage $deviceEvidence

                $nvStatus = 'FAIL'
                if ($gpuState.ServiceExists -and $gpuState.ServiceState -eq 'Running') {
                    $nvStatus = 'OK'; if ($gpuState.ServiceStartMode -ne 'Auto') { $nvStatus = 'WARN' }
                }
                $nvMessage = "nvlddmkm 存在=$($gpuState.ServiceExists)，State=$($gpuState.ServiceState)，StartMode=$($gpuState.ServiceStartMode)。"
                if ($gpuSkipNoAdapter) {
                    $nvStatus = 'SKIP'
                    $nvMessage = "$gpuSkipSuffix（只读观测：nvlddmkm 存在=$($gpuState.ServiceExists)，State=$($gpuState.ServiceState)）。"
                }
                $nvEvidence = @{ ServiceExists = [bool]$gpuState.ServiceExists; ServiceState = $gpuState.ServiceState; ServiceStartMode = $gpuState.ServiceStartMode; ServicePath = $gpuState.ServicePath }
                foreach ($key in $gpuAdapterEvidence.Keys) { $nvEvidence[$key] = $gpuAdapterEvidence[$key] }
                & $add 'Guest' 'Nvlddmkm' $nvStatus $nvMessage $nvEvidence

                $smiStatus = 'FAIL'; if ($gpuState.NvidiaSmiExists -and $gpuState.NvidiaSmiExitCode -eq 0) { $smiStatus = 'OK' }
                $smiFirstLine = ''
                if ($gpuState.NvidiaSmiOutput) { $smiFirstLine = ([string]$gpuState.NvidiaSmiOutput -split "`r?`n")[0] }
                $smiMessage = "nvidia-smi 存在=$($gpuState.NvidiaSmiExists)，退出码=$($gpuState.NvidiaSmiExitCode)。"
                if ($gpuSkipNoAdapter) {
                    $smiStatus = 'SKIP'
                    $smiMessage = "$gpuSkipSuffix（只读观测：nvidia-smi 存在=$($gpuState.NvidiaSmiExists)，退出码=$($gpuState.NvidiaSmiExitCode)）。"
                }
                $smiEvidence = @{ NvidiaSmiExists = [bool]$gpuState.NvidiaSmiExists; ExitCode = $gpuState.NvidiaSmiExitCode; OutputFirstLine = $smiFirstLine }
                foreach ($key in $gpuAdapterEvidence.Keys) { $smiEvidence[$key] = $gpuAdapterEvidence[$key] }
                & $add 'Guest' 'NvidiaSmi' $smiStatus $smiMessage $smiEvidence
            }

            $tsServiceStatus = 'FAIL'; if ($snap.TailscaleServiceExists -and $snap.TailscaleServiceStatus -eq 'Running') { $tsServiceStatus = 'OK' }
            & $add 'Guest' 'TailscaleService' $tsServiceStatus "Tailscale 服务存在=$($snap.TailscaleServiceExists)，Status=$($snap.TailscaleServiceStatus)。" @{ ServiceExists = [bool]$snap.TailscaleServiceExists; ServiceStatus = [string]$snap.TailscaleServiceStatus }

            $tsBackendStatus = 'WARN'
            if ($snap.TailscaleServiceExists -and $snap.TailscaleServiceStatus -eq 'Running' -and [string]$snap.TailscaleBackendState -eq 'Running' -and [bool]$snap.TailscaleOnline) { $tsBackendStatus = 'OK' }
            & $add 'Guest' 'TailscaleBackend' $tsBackendStatus "BackendState=$($snap.TailscaleBackendState)，Online=$([bool]$snap.TailscaleOnline)。" @{ BackendState = [string]$snap.TailscaleBackendState; Online = [bool]$snap.TailscaleOnline; TailscaleIPs = @($snap.TailscaleIPs); Error = [string]$snap.TailscaleStatusError }

            if (-not [bool]$snap.TailscaleKeyExpiryPresent) {
                & $add 'Guest' 'TailscaleKeyExpiry' 'SKIP' 'tailscale status --json 的 Self.KeyExpiry 字段不存在，跳过。' @{ FieldPresent = $false }
            } else {
                $expiryText = [string](Get-MusePropertyValue $snap 'TailscaleKeyExpiry' '')
                if ([string]::IsNullOrWhiteSpace($expiryText)) {
                    & $add 'Guest' 'TailscaleKeyExpiry' 'WARN' 'Self.KeyExpiry 字段存在但值为空。' @{ FieldPresent = $true; KeyExpiry = $expiryText }
                } else {
                    try {
                        $expiryUtc = [datetime]::Parse($expiryText, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                        $expiryStatus = 'OK'; if ($expiryUtc -le [datetime]::UtcNow) { $expiryStatus = 'WARN' }
                        & $add 'Guest' 'TailscaleKeyExpiry' $expiryStatus "Tailscale 密钥到期时间：$expiryText。" @{ FieldPresent = $true; KeyExpiry = $expiryText; Expired = ($expiryUtc -le [datetime]::UtcNow) }
                    } catch {
                        & $add 'Guest' 'TailscaleKeyExpiry' 'WARN' "无法解析 Self.KeyExpiry：$expiryText" @{ FieldPresent = $true; KeyExpiry = $expiryText; Error = $_.Exception.Message }
                    }
                }
            }

            $stability = [ordered]@{
                PowerStandbyAc = @($snap.PowerStandbyAc)
                PowerMonitorAc = @($snap.PowerMonitorAc)
                PowerDiskAc = @($snap.PowerDiskAc)
                HibernateEnabled = $snap.HibernateEnabled
                LockScreenVideoCfg = @($snap.LockScreenVideoCfg)
                ConsoleLockCfg = @($snap.ConsoleLockCfg)
                ScreenSaverPolicyActive = $snap.ScreenSaverPolicyActive
                ScreenSaverUserActive = $snap.ScreenSaverUserActive
                ScreenSaverUserTimeout = $snap.ScreenSaverUserTimeout
                ScreenSaverIsSecure = $snap.ScreenSaverIsSecure
                NoLockScreen = $snap.NoLockScreen
                RdpPolicyMaxIdleTime = $snap.RdpPolicyMaxIdleTime
                RdpPolicyMaxDisconnectionTime = $snap.RdpPolicyMaxDisconnectionTime
                RdpPolicyMaxConnectionTime = $snap.RdpPolicyMaxConnectionTime
                WuNoAutoRebootWithLoggedOnUsers = $snap.WuNoAutoRebootWithLoggedOnUsers
                WuNoAutoUpdate = $snap.WuNoAutoUpdate
            }
            & $add 'Guest' 'StabilityCurrentValues' 'OK' '电源、屏保、锁屏、RDP 超时、Windows Update 重启策略当前值（本批只读取，稳定性写入在后续批次实现）。' $stability
        } catch {
            & $add 'Guest' 'GuestAccess' 'FAIL' "客户机只读检查失败：$($_.Exception.Message)" @{ CredentialProvided = [bool]$GuestCredential; StatePresent = [bool]$ExistingState }
        }
    }

    $summary = [ordered]@{ OK = 0; WARN = 0; FAIL = 0; SKIP = 0 }
    foreach ($check in $checks) {
        if ($summary.Contains($check.Status)) { $summary[$check.Status] = [int]$summary[$check.Status] + 1 }
    }
    return [ordered]@{
        Success = $true
        Stage = 'Doctor'
        VmName = $VmName
        Managed = $managedNetwork
        ManagedBasis = $managedBasis
        GeneratedAt = (Get-Date).ToString('s')
        ReportPath = $ReportPath
        TailscaleMaskedByDefault = $true
        Summary = $summary
        Checks = @($checks.ToArray())
    }
}