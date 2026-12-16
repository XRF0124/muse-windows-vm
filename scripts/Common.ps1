# MuseWindowsVM 公共函数。只定义函数，不在加载时修改主机或虚拟机。

function Get-MusePropertyValue {
    param([object]$Object, [string]$Name, [object]$Default)
    if ($null -ne $Object -and $Object.PSObject.Properties.Name -contains $Name) {
        return $Object.$Name
    }
    return $Default
}

function Resolve-MuseDriveRoot {
    param([string]$DriveLetter)
    $letter = $DriveLetter.Trim().TrimEnd(':')
    if ($letter -notmatch '^[A-Za-z]$') { throw "无效盘符：$DriveLetter" }
    return $letter + ':\'
}

function Get-MuseNetworkPlan {
    param([string]$NatPrefix, [string]$HostNatAddress, [string]$GuestIpAddress, [string[]]$DnsServers = @('1.1.1.1', '8.8.8.8'))
    if ($NatPrefix -notmatch '^((?:[0-9]{1,3}\.){3}[0-9]{1,3})/([0-9]{1,2})$') {
        throw "NatPrefix 格式无效：$NatPrefix"
    }
    $prefixLength = [int]$Matches[2]
    if ($prefixLength -ne 24) { throw '当前自动地址分配只支持 /24 NAT 网段，请修改 NatPrefix。' }
    $parsed = $null
    if (-not [Net.IPAddress]::TryParse($Matches[1], [ref]$parsed)) { throw "NAT 网段地址无效：$NatPrefix" }
    $bytes = $parsed.GetAddressBytes()
    $base = "$($bytes[0]).$($bytes[1]).$($bytes[2])"
    $hostAddress = if ([string]::IsNullOrWhiteSpace($HostNatAddress)) { "$base.1" } else { $HostNatAddress }
    $guestAddress = if ([string]::IsNullOrWhiteSpace($GuestIpAddress)) { "$base.10" } else { $GuestIpAddress }
    foreach ($entry in @(@{ Name = 'HostNatAddress'; Value = $hostAddress }, @{ Name = 'GuestIpAddress'; Value = $guestAddress })) {
        $address = $null
        if (-not [Net.IPAddress]::TryParse($entry.Value, [ref]$address)) { throw "$($entry.Name) 不是有效 IPv4 地址。" }
        $parts = $address.GetAddressBytes()
        if ($parts[3] -eq 0 -or $parts[3] -eq 255 -or "$($parts[0]).$($parts[1]).$($parts[2])" -ne $base) {
            throw "$($entry.Name)=$($entry.Value) 不在可用 NAT /24 主机地址范围内。"
        }
    }
    if ($hostAddress -eq $guestAddress) { throw 'HostNatAddress 与 GuestIpAddress 不能相同。' }
    if (-not $DnsServers -or $DnsServers.Count -eq 0) { throw '至少需要一台 DNS 服务器。' }
    foreach ($dns in $DnsServers) {
        $parsedDns = $null
        if (-not [Net.IPAddress]::TryParse($dns, [ref]$parsedDns)) { throw "DNS 地址无效：$dns" }
    }
    return [pscustomobject]@{
        NatPrefix = "$base.0/24"
        PrefixLength = 24
        HostAddress = $hostAddress
        GuestAddress = $guestAddress
        DnsServers = @($DnsServers)
    }
}

function Get-MuseNvidiaPartitionableGpu {
    $gpu = Get-VMHostPartitionableGpu -ErrorAction Stop | Where-Object { $_.Name -match 'VEN_10DE' } | Select-Object -First 1
    if (-not $gpu) { throw '未检测到支持 GPU-PV 的 NVIDIA 显卡，或当前驱动不支持 GPU 分区。' }
    return $gpu
}

function Get-MuseGpuQuota {
    param([object]$PartitionableGpu, [int]$GpuPercent)
    if ($GpuPercent -lt 1 -or $GpuPercent -gt 100) { throw 'GpuPercent 必须在 1 到 100 之间。' }
    $totalVram = [uint64](Get-MusePropertyValue $PartitionableGpu 'TotalVRAM' 0)
    if ($totalVram -eq 0) { throw '驱动没有报告 TotalVRAM，无法安全计算显存分区；已停止，不使用猜测值。' }
    $vramBytes = [uint64][Math]::Floor(([decimal]$totalVram * [decimal]$GpuPercent) / 100)
    if ($vramBytes -lt 1) { $vramBytes = 1 }
    if ($vramBytes -gt $totalVram) { throw '计算后的 VRAM 超过主机总显存。' }
    # Compute/Encode/Decode 使用十亿分比；VRAM 使用字节，不能混用单位。
    $resourceQuota = [uint64]([int64]$GpuPercent * 10000000)
    return [pscustomobject]@{
        TotalVramBytes = $totalVram
        VramBytes = $vramBytes
        ResourceQuota = $resourceQuota
    }
}

function Set-MuseGpuPartition {
    param([string]$VmName, [int]$GpuPercent, [object]$PartitionableGpu)
    $existing = Get-VMGpuPartitionAdapter -VMName $VmName -ErrorAction SilentlyContinue
    if ($GpuPercent -eq 0) {
        if ($existing) { Remove-VMGpuPartitionAdapter -VMName $VmName -ErrorAction Stop }
        return [pscustomobject]@{ GpuPercent = 0; VramBytes = 0; ResourceQuota = 0 }
    }
    if (-not $existing) { Add-VMGpuPartitionAdapter -VMName $VmName -ErrorAction Stop }
    # GPU-PV 实测必须预留足够 MMIO；默认 128MiB/512MiB 会使 VirtualRender 以 Code 43 启动失败。
    # 此函数只由创建流程或已确认关机后的资源配置流程调用，不在虚拟机运行中修改这些属性。
    Set-VM -Name $VmName -GuestControlledCacheTypes $true -LowMemoryMappedIoSpace 3GB -HighMemoryMappedIoSpace 33280MB -ErrorAction Stop
    $quota = Get-MuseGpuQuota -PartitionableGpu $PartitionableGpu -GpuPercent $GpuPercent
    Set-VMGpuPartitionAdapter -VMName $VmName `
        -MinPartitionVRAM 0 -MaxPartitionVRAM $quota.VramBytes -OptimalPartitionVRAM $quota.VramBytes `
        -MinPartitionEncode 0 -MaxPartitionEncode $quota.ResourceQuota -OptimalPartitionEncode $quota.ResourceQuota `
        -MinPartitionDecode 0 -MaxPartitionDecode $quota.ResourceQuota -OptimalPartitionDecode $quota.ResourceQuota `
        -MinPartitionCompute 0 -MaxPartitionCompute $quota.ResourceQuota -OptimalPartitionCompute $quota.ResourceQuota -ErrorAction Stop
    $actual = Get-VMGpuPartitionAdapter -VMName $VmName -ErrorAction Stop
    foreach ($resource in @('VRAM', 'Encode', 'Decode', 'Compute')) {
        $expected = if ($resource -eq 'VRAM') { [uint64]$quota.VramBytes } else { [uint64]$quota.ResourceQuota }
        $maximum = [uint64](Get-MusePropertyValue $actual "MaxPartition$resource" ([uint64]::MaxValue))
        $optimal = [uint64](Get-MusePropertyValue $actual "OptimalPartition$resource" ([uint64]::MaxValue))
        $minimum = [uint64](Get-MusePropertyValue $actual "MinPartition$resource" ([uint64]::MaxValue))
        if ($minimum -ne 0 -or $maximum -ne $expected -or $optimal -ne $expected) {
            throw "GPU $resource 配额回读不一致：Min=$minimum, Optimal=$optimal, Max=$maximum，期望 Max/Optimal=$expected。"
        }
        $current = Get-MusePropertyValue $actual "CurrentPartition$resource" $null
        if ($null -ne $current -and [uint64]$current -gt $maximum) {
            throw "GPU $resource 当前值 $current 大于最大值 $maximum，已停止。"
        }
    }
    return [pscustomobject]@{
        GpuPercent = $GpuPercent
        VramBytes = [uint64]$quota.VramBytes
        ResourceQuota = [uint64]$quota.ResourceQuota
        ReadbackVerified = $true
    }
}

function Assert-MuseMemoryStartAvailable {
    param([uint64]$RequestedBytes, [uint64]$HostReserveBytes, [string]$ExcludeVmName)
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    $availableBytes = [uint64]$os.FreePhysicalMemory * 1KB
    $runningOthers = @(Get-VM -ErrorAction Stop | Where-Object { $_.State -eq 'Running' -and $_.Name -ne $ExcludeVmName })
    $otherBytes = [uint64](($runningOthers | ForEach-Object { [uint64]$_.MemoryAssigned } | Measure-Object -Sum).Sum)
    $requiredBytes = $RequestedBytes + $HostReserveBytes
    if ($availableBytes -lt $requiredBytes) {
        $names = if ($runningOthers.Count) { ($runningOthers | ForEach-Object Name) -join ', ' } else { '无' }
        throw "可用内存不足，已取消开机：当前可用 $([Math]::Round($availableBytes / 1GB, 2))GB；本次需要 $([Math]::Round($RequestedBytes / 1GB, 2))GB，并要求给主机保留 $([Math]::Round($HostReserveBytes / 1GB, 2))GB。其他运行中虚拟机占用约 $([Math]::Round($otherBytes / 1GB, 2))GB（$names）。请先由用户释放内存，脚本不会硬启动。"
    }
    return [pscustomobject]@{
        AvailableBytes = $availableBytes
        RequestedBytes = $RequestedBytes
        HostReserveBytes = $HostReserveBytes
        OtherRunningVmBytes = $otherBytes
    }
}

function Stop-MuseVmGracefully {
    param([string]$VmName, [int]$TimeoutSeconds = 30, [int]$MaxAttempts = 3)
    $lastError = '未知错误'
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $vm = Get-VM -Name $VmName -ErrorAction Stop
        if ($vm.State -eq 'Off') { return $vm }
        try {
            # 不使用 -Force、-TurnOff 或 -Save；默认走 Hyper-V 来宾关闭服务。
            Stop-VM -Name $VmName -ErrorAction Stop
        } catch {
            $lastError = $_.Exception.Message
        }
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while ((Get-Date) -lt $deadline) {
            $vm = Get-VM -Name $VmName -ErrorAction Stop
            if ($vm.State -eq 'Off') { return $vm }
            Start-Sleep -Seconds 2
        }
        if ($attempt -lt $MaxAttempts) { Start-Sleep -Seconds 5 }
    }
    throw "正常关机在 $MaxAttempts 次尝试后仍未完成：$lastError。可能正在锁屏、关机受阻或来宾关闭服务不可用；未使用强制断电。请由用户保存工作并在虚拟机内处理后重试。"
}

function Copy-MuseFileToGuestWithHash {
    param([System.Management.Automation.Runspaces.PSSession]$Session, [string]$SourcePath, [string]$DestinationPath, [int]$MaxAttempts = 2)
    $source = Get-Item -LiteralPath $SourcePath -ErrorAction Stop
    $sourceHash = (Get-FileHash -LiteralPath $SourcePath -Algorithm SHA256 -ErrorAction Stop).Hash
    $lastError = '未知传输错误'
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $temporary = "$DestinationPath.$([guid]::NewGuid().ToString('N')).upload"
        try {
            Invoke-Command -Session $Session -ScriptBlock {
                param($Destination, $Temporary)
                $parent = Split-Path -Parent $Destination
                New-Item -ItemType Directory -Path $parent -Force | Out-Null
                Remove-Item -LiteralPath $Temporary -Force -ErrorAction SilentlyContinue
            } -ArgumentList $DestinationPath, $temporary -ErrorAction Stop
            Copy-Item -ToSession $Session -LiteralPath $SourcePath -Destination $temporary -Force -ErrorAction Stop
            $remote = Invoke-Command -Session $Session -ScriptBlock {
                param($Temporary, $Destination)
                $item = Get-Item -LiteralPath $Temporary -ErrorAction Stop
                $hash = (Get-FileHash -LiteralPath $Temporary -Algorithm SHA256 -ErrorAction Stop).Hash
                [pscustomobject]@{ Length = [uint64]$item.Length; Hash = $hash }
            } -ArgumentList $temporary, $DestinationPath -ErrorAction Stop
            if ([uint64]$remote.Length -ne [uint64]$source.Length -or $remote.Hash -ne $sourceHash) {
                throw "长度或 SHA256 不一致（源 $($source.Length)，目标 $($remote.Length)）。"
            }
            Invoke-Command -Session $Session -ScriptBlock {
                param($Temporary, $Destination)
                Move-Item -LiteralPath $Temporary -Destination $Destination -Force -ErrorAction Stop
            } -ArgumentList $temporary, $DestinationPath -ErrorAction Stop
            return [pscustomobject]@{ Attempts = $attempt; Bytes = [uint64]$source.Length; SHA256 = $sourceHash; Verified = $true }
        } catch {
            $lastError = $_.Exception.Message
            Invoke-Command -Session $Session -ScriptBlock { param($Path) Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue } -ArgumentList $temporary -ErrorAction SilentlyContinue
        }
    }
    throw "文件传入虚拟机在 $MaxAttempts 次尝试后仍未通过长度和 SHA256 校验：$lastError。不会执行未校验文件。"
}

function Copy-MuseDirectoryToGuestWithHash {
    param([System.Management.Automation.Runspaces.PSSession]$Session, [string]$SourceDirectory, [string]$DestinationDirectory, [int]$MaxAttempts = 2)
    $sourceRoot = [IO.Path]::GetFullPath($SourceDirectory).TrimEnd('\')
    $sourceFiles = @(Get-ChildItem -LiteralPath $sourceRoot -Recurse -File -ErrorAction Stop)
    if (-not $sourceFiles.Count) { throw "源目录为空：$sourceRoot" }
    $expected = @($sourceFiles | ForEach-Object {
        [pscustomobject]@{
            Relative = $_.FullName.Substring($sourceRoot.Length).TrimStart('\')
            Length = [uint64]$_.Length
            Hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256 -ErrorAction Stop).Hash
        }
    })
    $lastError = '未知目录传输错误'
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $temporaryRoot = "$DestinationDirectory.$([guid]::NewGuid().ToString('N')).upload"
        $staged = Join-Path $temporaryRoot (Split-Path -Leaf $sourceRoot)
        try {
            Invoke-Command -Session $Session -ScriptBlock {
                param($Root)
                New-Item -ItemType Directory -Path $Root -Force | Out-Null
            } -ArgumentList $temporaryRoot -ErrorAction Stop
            Copy-Item -ToSession $Session -LiteralPath $sourceRoot -Destination $temporaryRoot -Recurse -Force -ErrorAction Stop
            $actual = @(Invoke-Command -Session $Session -ScriptBlock {
                param($Root)
                $files = @(Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction Stop)
                $files | ForEach-Object {
                    [pscustomobject]@{
                        Relative = $_.FullName.Substring($Root.Length).TrimStart('\')
                        Length = [uint64]$_.Length
                        Hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256 -ErrorAction Stop).Hash
                    }
                }
            } -ArgumentList $staged -ErrorAction Stop)
            $actualMap = @{}
            foreach ($item in $actual) { $actualMap[$item.Relative] = $item }
            $mismatch = @($expected | Where-Object {
                -not $actualMap.ContainsKey($_.Relative) -or [uint64]$actualMap[$_.Relative].Length -ne [uint64]$_.Length -or $actualMap[$_.Relative].Hash -ne $_.Hash
            })
            if ($actual.Count -ne $expected.Count -or $mismatch.Count) {
                throw "目录校验失败：源文件 $($expected.Count)，目标文件 $($actual.Count)，不匹配 $($mismatch.Count)。"
            }
            Invoke-Command -Session $Session -ScriptBlock {
                param($Staged, $Destination, $TemporaryRoot)
                $parent = Split-Path -Parent $Destination
                New-Item -ItemType Directory -Path $parent -Force | Out-Null
                if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Recurse -Force -ErrorAction Stop }
                Move-Item -LiteralPath $Staged -Destination $Destination -ErrorAction Stop
                Remove-Item -LiteralPath $TemporaryRoot -Recurse -Force -ErrorAction SilentlyContinue
            } -ArgumentList $staged, $DestinationDirectory, $temporaryRoot -ErrorAction Stop
            return [pscustomobject]@{ Attempts = $attempt; Files = $expected.Count; Bytes = [uint64](($expected | Measure-Object Length -Sum).Sum); Verified = $true }
        } catch {
            $lastError = $_.Exception.Message
            Invoke-Command -Session $Session -ScriptBlock { param($Root) Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue } -ArgumentList $temporaryRoot -ErrorAction SilentlyContinue
        }
    }
    throw "驱动目录传入虚拟机在 $MaxAttempts 次尝试后仍未通过逐文件长度和 SHA256 校验：$lastError。"
}

function Convert-MuseIPv4AddressToUInt32 {
    param([Parameter(Mandatory = $true)][string]$Address)
    $parsed = $null
    if (-not [Net.IPAddress]::TryParse($Address, [ref]$parsed) -or $parsed.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
        throw "无效 IPv4 地址：$Address"
    }
    $bytes = $parsed.GetAddressBytes()
    return [uint32]([uint64]$bytes[0] * 16777216 + [uint64]$bytes[1] * 65536 + [uint64]$bytes[2] * 256 + [uint64]$bytes[3])
}

function Get-MuseIPv4PrefixMask {
    param([Parameter(Mandatory = $true)][int]$PrefixLength)
    if ($PrefixLength -lt 0 -or $PrefixLength -gt 32) { throw "无效 IPv4 前缀长度：$PrefixLength" }
    if ($PrefixLength -eq 0) { return [uint32]0 }
    $mask = [uint64]4294967296 - [uint64][Math]::Pow(2, 32 - $PrefixLength)
    return [uint32]$mask
}

function Test-MuseIPv4CidrOverlap {
    param([Parameter(Mandatory = $true)][string]$NetworkA, [Parameter(Mandatory = $true)][int]$PrefixLengthA,
        [Parameter(Mandatory = $true)][string]$NetworkB, [Parameter(Mandatory = $true)][int]$PrefixLengthB)
    $a = [uint64](Convert-MuseIPv4AddressToUInt32 -Address $NetworkA)
    $b = [uint64](Convert-MuseIPv4AddressToUInt32 -Address $NetworkB)
    $maskA = [uint64](Get-MuseIPv4PrefixMask -PrefixLength $PrefixLengthA)
    $maskB = [uint64](Get-MuseIPv4PrefixMask -PrefixLength $PrefixLengthB)
    $startA = $a -band $maskA
    $endA = $startA + ([uint64][uint32]::MaxValue - $maskA)
    $startB = $b -band $maskB
    $endB = $startB + ([uint64][uint32]::MaxValue - $maskB)
    return ($startA -le $endB -and $startB -le $endA)
}

function Get-MuseNetworkConflictReport {
    param([Parameter(Mandatory = $true)][object]$NetworkPlan, [Parameter(Mandatory = $true)][string]$VmSwitchName,
        [Parameter(Mandatory = $true)][string]$NatName, [object[]]$HostAddresses, [object[]]$NatEntries, [object]$Switch)
    $natPrefix = [string](Get-MusePropertyValue $NetworkPlan 'NatPrefix' '')
    if ($natPrefix -notmatch '^((?:[0-9]{1,3}\.){3}[0-9]{1,3})/([0-9]{1,2})$') {
        throw "网络规划中的 NatPrefix 无效：$natPrefix"
    }
    $natNetwork = $Matches[1]
    $natPrefixLength = [int]$Matches[2]
    $hostNatAddress = [string](Get-MusePropertyValue $NetworkPlan 'HostAddress' '')
    $conflicts = New-Object System.Collections.Generic.List[string]
    $hostNicOverlaps = New-Object System.Collections.Generic.List[object]
    $netNatOverlaps = New-Object System.Collections.Generic.List[object]

    if (-not $PSBoundParameters.ContainsKey('Switch')) {
        $switchValue = Get-VMSwitch -Name $VmSwitchName -ErrorAction SilentlyContinue
    } else {
        $switchValue = $Switch
    }
    if ($switchValue -and [string]$switchValue.SwitchType -ne 'Internal') {
        $conflicts.Add("虚拟交换机 $VmSwitchName 已存在且类型为 $($switchValue.SwitchType)，不是 Internal。")
    }

    if (-not $PSBoundParameters.ContainsKey('NatEntries')) {
        $natValues = @(Get-NetNat -ErrorAction SilentlyContinue)
    } else {
        $natValues = @($NatEntries)
    }
    foreach ($natEntry in $natValues) {
        $entryName = [string](Get-MusePropertyValue $natEntry 'Name' '')
        $entryPrefix = [string](Get-MusePropertyValue $natEntry 'InternalIPInterfaceAddressPrefix' '')
        if (-not $entryPrefix) { continue }
        foreach ($onePrefix in @($entryPrefix -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
            if ($onePrefix -notmatch '^((?:[0-9]{1,3}\.){3}[0-9]{1,3})/([0-9]{1,2})$') { continue }
            $entryNetwork = $Matches[1]
            $entryPrefixLength = [int]$Matches[2]
            if ($entryName -eq $NatName) {
                if ($onePrefix -ne $natPrefix) {
                    $item = [pscustomobject]@{ Name = $entryName; Prefix = $onePrefix }
                    $netNatOverlaps.Add($item)
                    $conflicts.Add("NAT $NatName 已使用 $onePrefix，与本次配置 $natPrefix 不一致。")
                }
                continue
            }
            if (Test-MuseIPv4CidrOverlap -NetworkA $natNetwork -PrefixLengthA $natPrefixLength -NetworkB $entryNetwork -PrefixLengthB $entryPrefixLength) {
                $item = [pscustomobject]@{ Name = $entryName; Prefix = $onePrefix }
                $netNatOverlaps.Add($item)
                $conflicts.Add("NAT $entryName 的网段 $onePrefix 与本次 NAT 网段 $natPrefix 重叠。")
            }
        }
    }

    if (-not $PSBoundParameters.ContainsKey('HostAddresses')) {
        $addressValues = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop)
    } else {
        $addressValues = @($HostAddresses)
    }
    $ownAlias = "vEthernet ($VmSwitchName)"
    $excludedOwn = $false
    foreach ($addressEntry in $addressValues) {
        $ip = [string](Get-MusePropertyValue $addressEntry 'IPAddress' '')
        $alias = [string](Get-MusePropertyValue $addressEntry 'InterfaceAlias' '')
        $prefixLengthValue = Get-MusePropertyValue $addressEntry 'PrefixLength' $null
        if (-not $ip -or $ip -like '127.*' -or $null -eq $prefixLengthValue) { continue }
        $addressPrefixLength = [int]$prefixLengthValue
        if ($alias -eq $ownAlias -and $ip -eq $hostNatAddress -and $addressPrefixLength -eq $natPrefixLength) {
            $excludedOwn = $true
            continue
        }
        if (Test-MuseIPv4CidrOverlap -NetworkA $natNetwork -PrefixLengthA $natPrefixLength -NetworkB $ip -PrefixLengthB $addressPrefixLength) {
            $item = [pscustomobject]@{ InterfaceAlias = $alias; IPAddress = $ip; PrefixLength = $addressPrefixLength }
            $hostNicOverlaps.Add($item)
            $conflicts.Add("主机网卡 $alias ($ip/$addressPrefixLength) 与本次 NAT 网段 $natPrefix 重叠。")
        }
    }

    $uniqueConflicts = @()
    if ($conflicts.Count -gt 0) { $uniqueConflicts = @($conflicts.ToArray() | Select-Object -Unique) }
    $switchType = ''
    if ($switchValue) { $switchType = [string]$switchValue.SwitchType }
    return [pscustomobject]@{
        Ok = ($uniqueConflicts.Count -eq 0)
        Conflicts = $uniqueConflicts
        SwitchExists = [bool]$switchValue
        SwitchType = $switchType
        NatName = $NatName
        NatPrefix = $natPrefix
        NetNatOverlaps = @($netNatOverlaps.ToArray())
        HostNicOverlaps = @($hostNicOverlaps.ToArray())
        OwnInterfaceExcluded = $excludedOwn
    }
}

function Assert-MuseNetworkConflictFree {
    param([Parameter(Mandatory = $true)][object]$NetworkPlan, [Parameter(Mandatory = $true)][string]$VmSwitchName,
        [Parameter(Mandatory = $true)][string]$NatName)
    $report = Get-MuseNetworkConflictReport -NetworkPlan $NetworkPlan -VmSwitchName $VmSwitchName -NatName $NatName
    if (-not $report.Ok) {
        throw ("网络预检失败，未修改交换机、NAT 或主机地址：`r`n- " + ($report.Conflicts -join "`r`n- "))
    }
    return $report
}

function Get-MuseHostNvidiaDriver {
    # 只读检测主机 NVIDIA 驱动，不写清单、不计算逐文件哈希。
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

function Get-GuestGpuState {
    param([System.Management.Automation.PSCredential]$GuestCredential, [string]$VmName, [switch]$NoDelay)
    if (-not $VmName) {
        $VmName = [string](Get-Variable -Name VmName -Scope 1 -ValueOnly -ErrorAction SilentlyContinue)
    }
    if (-not $VmName) { throw 'Get-GuestGpuState 缺少 VmName。' }
    return Invoke-Command -VMName $VmName -Credential $GuestCredential -ScriptBlock {
        param([bool]$SkipDelay)
        $device = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -match 'NVIDIA' } | Select-Object -First 1
        $problem = $null
        if ($device) {
            $problemProperty = Get-PnpDeviceProperty -InstanceId $device.InstanceId -KeyName 'DEVPKEY_Device_ProblemCode' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($problemProperty -and $problemProperty.PSObject.Properties.Name -contains 'Data') { $problem = $problemProperty.Data }
        }
        $smiPath = Join-Path $env:SystemRoot 'System32\nvidia-smi.exe'
        $smiOutput = $null
        $smiExit = $null
        if (Test-Path -LiteralPath $smiPath) {
            $smiOutput = (& $smiPath 2>&1 | Out-String).Trim()
            $smiExit = $LASTEXITCODE
        }
        if (-not $SkipDelay) { Start-Sleep -Seconds 3 }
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
    } -ArgumentList ([bool]$NoDelay) -ErrorAction Stop
}

function Test-GuestGpuState {
    param([object]$State)
    $deviceHealthy = ($null -ne $State.DeviceStatus -and $State.DeviceStatus -eq 'OK' -and $null -ne $State.DeviceProblem -and [int]$State.DeviceProblem -eq 0)
    $serviceHealthy = ($State.ServiceExists -and $State.ServiceState -eq 'Running')
    $smiHealthy = ($State.NvidiaSmiExists -and $State.NvidiaSmiExitCode -eq 0)
    return [pscustomobject]@{
        Success = $deviceHealthy -and $serviceHealthy -and $smiHealthy
        DeviceHealthy = $deviceHealthy
        NvlddmkmRunning = $serviceHealthy
        NvidiaSmiHealthy = $smiHealthy
    }
}
