[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$ConfigPath,
    [string]$WindowsIsoPath,
    [ValidateSet('Unattend', 'Manual')]
    [string]$WindowsInstallMode,
    [switch]$ValidateOnly,
    [switch]$NoStart
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$commonPath = Join-Path $PSScriptRoot 'Common.ps1'
if (-not (Test-Path -LiteralPath $commonPath)) { throw "找不到公共函数：$commonPath" }
. $commonPath

function Assert-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw '请以管理员身份运行安装脚本。'
    }
}

function Test-HardwareRoute {
    # 以真实 Hyper-V 管理能力为准；固件标志 False 只作提示，不能否决已能运行 Hyper-V 的主机。
    $vmHost = Get-VMHost -ErrorAction Stop
    $computer = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
    $firmwareFlag = Get-MusePropertyValue $computer 'HyperVRequirementVirtualizationFirmwareEnabled' $null
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    if ($cpu.Manufacturer -ne 'GenuineIntel' -and $cpu.Name -notmatch 'Intel') {
        throw "当前 CPU 为 $($cpu.Name)，此版本只验证 Intel CPU + NVIDIA GPU-PV 路线。"
    }
    $amd = Get-CimInstance Win32_VideoController | Where-Object {
        $_.PNPDeviceID -match 'VEN_1002' -or $_.Name -match '\bAMD\b|\bRadeon\b'
    }
    if ($amd) {
        throw '检测到 AMD 显卡。此版本不适配 AMD，已停止，不会强行套用 NVIDIA GPU-PV。'
    }
    $nvidia = Get-CimInstance Win32_VideoController | Where-Object { $_.Name -match 'NVIDIA' } | Select-Object -First 1
    if (-not $nvidia) { throw '未检测到 NVIDIA 显卡。' }
    $partitionable = Get-MuseNvidiaPartitionableGpu
    return [pscustomobject]@{
        CpuName = $cpu.Name
        LogicalProcessors = [int]$cpu.NumberOfLogicalProcessors
        GpuName = $nvidia.Name
        DriverVersion = $nvidia.DriverVersion
        HyperVAvailable = ($null -ne $vmHost)
        VirtualizationFirmwareEnabled = $firmwareFlag
        PartitionableGpu = $partitionable
    }
}

function Test-WindowsIso {
    param([string]$Path, [string]$ImageName)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) {
        throw '找不到 Windows 11 ISO。请从微软官方下载 Windows 11 专业版镜像，并修改配置中的 WindowsIsoPath。'
    }
    $mounted = $null
    try {
        $mounted = Mount-DiskImage -ImagePath $Path -PassThru -ErrorAction Stop
        $volume = $mounted | Get-Volume
        if (-not $volume.DriveLetter) { throw 'ISO 已挂载，但没有可用盘符。' }
        $root = Resolve-MuseDriveRoot -DriveLetter ([string]$volume.DriveLetter)
        $wim = Join-Path $root 'sources\install.wim'
        $esd = Join-Path $root 'sources\install.esd'
        $imagePath = if (Test-Path -LiteralPath $wim) { $wim } elseif (Test-Path -LiteralPath $esd) { $esd } else { throw 'ISO 中找不到 sources\install.wim 或 install.esd。' }
        $images = Get-WindowsImage -ImagePath $imagePath -ErrorAction Stop
        $selected = $null
        if (-not [string]::IsNullOrWhiteSpace($ImageName) -and $ImageName -ne 'auto') {
            $selected = $images | Where-Object { $_.ImageName -eq $ImageName } | Select-Object -First 1
        }
        # 兼容中文官方 ISO，并兼容早期示例中的 Windows 11 Pro 默认值。
        if (-not $selected -and ($ImageName -eq 'auto' -or $ImageName -eq 'Windows 11 Pro' -or [string]::IsNullOrWhiteSpace($ImageName))) {
            foreach ($preferredName in @('Windows 11 Pro', 'Windows 11 专业版')) {
                $selected = $images | Where-Object { $_.ImageName -eq $preferredName } | Select-Object -First 1
                if ($selected) { break }
            }
        }
        if (-not $selected) {
            $available = ($images | ForEach-Object { $_.ImageName }) -join '; '
            throw "ISO 中找不到版本 '$ImageName'。可用版本：$available。请修改 WindowsImageName，或设为 auto 自动选择专业版。"
        }
        return $selected
    } finally {
        if ($mounted) { Dismount-DiskImage -ImagePath $Path -ErrorAction SilentlyContinue | Out-Null }
    }
}

function New-PrivateNetwork {
    param([object]$NetworkPlan)
    $switch = Get-VMSwitch -Name $VmSwitchName -ErrorAction SilentlyContinue
    if ($switch -and $switch.SwitchType -ne 'Internal') {
        throw "虚拟交换机 $VmSwitchName 已存在但不是 Internal，停止以免改动现有网络。"
    }
    $nat = Get-NetNat -Name $NatName -ErrorAction SilentlyContinue
    if ($nat -and $nat.InternalIPInterfaceAddressPrefix -ne $NetworkPlan.NatPrefix) {
        throw "NAT $NatName 已使用 $($nat.InternalIPInterfaceAddressPrefix)，与本次配置 $($NetworkPlan.NatPrefix) 不一致。已停止，未修改现有 NAT；请复用现有网段，或换一个不冲突的 NAT 名称和网段。"
    }
    if (-not $nat) {
        $conflict = Get-NetNat -ErrorAction SilentlyContinue | Where-Object { $_.InternalIPInterfaceAddressPrefix -eq $NetworkPlan.NatPrefix }
        if ($conflict) { throw "NAT 网段 $($NetworkPlan.NatPrefix) 已被其他 NetNat 使用，请修改 NatPrefix。" }
    }

    if (-not $switch) {
        $switch = New-VMSwitch -Name $VmSwitchName -SwitchType Internal -ErrorAction Stop
    }
    $interfaceAlias = "vEthernet ($VmSwitchName)"
    $existingAddress = Get-NetIPAddress -InterfaceAlias $interfaceAlias -IPAddress $NetworkPlan.HostAddress -ErrorAction SilentlyContinue
    if (-not $existingAddress) {
        New-NetIPAddress -InterfaceAlias $interfaceAlias -IPAddress $NetworkPlan.HostAddress -PrefixLength $NetworkPlan.PrefixLength -ErrorAction Stop | Out-Null
    }
    if (-not $nat) {
        New-NetNat -Name $NatName -InternalIPInterfaceAddressPrefix $NetworkPlan.NatPrefix -ErrorAction Stop | Out-Null
    }
}

function New-UnattendXml {
    $safeComputerName = [Security.SecurityElement]::Escape($VmName)
    $safeImageName = [Security.SecurityElement]::Escape($WindowsImageName)
    $imageKey = '/IMAGE/NAME'
    $imageValue = $safeImageName
    if ($WindowsImageIndex -and [int]$WindowsImageIndex -gt 0) {
        $imageKey = '/IMAGE/INDEX'
        $imageValue = [string][int]$WindowsImageIndex
    }
    $safeUserName = [Security.SecurityElement]::Escape($GuestUserName)
    $safeTimeZone = [Security.SecurityElement]::Escape($TimeZone)
    # 无人值守安装必须提供一个可接受的密钥来跳过“产品密钥”页面；默认使用微软公开的
    # Windows 11 专业版 KMS 客户端安装密钥，只用于通过安装界面，不代表已激活。
    $productKey = if ($WindowsProductKey) { ([string]$WindowsProductKey).ToUpperInvariant() } else { 'W269N-WFGWX-YVC9B-4J6C9-T83GX' }
    $productKey = $productKey -replace '\s', ''
    if ($productKey -notmatch '^([A-Z0-9]{5}-){4}[A-Z0-9]{5}$') { throw 'WindowsProductKey 格式无效。' }
    $safeProductKey = [Security.SecurityElement]::Escape($productKey)
    $accountBlock = ''
    $autoLogonBlock = ''
    $blankPasswordCommands = ''
    if ($GuestAccountMode -eq 'Blank') {
        $accountBlock = @"
            <UserAccounts>
                <LocalAccounts>
                    <LocalAccount wcm:action="add">
                        <Password><Value></Value><PlainText>true</PlainText></Password>
                        <Description>Muse VM user</Description>
                        <DisplayName>$safeUserName</DisplayName>
                        <Group>Administrators</Group>
                        <Name>$safeUserName</Name>
                    </LocalAccount>
                </LocalAccounts>
            </UserAccounts>
"@
        if ($EnableAutoLogon) {
            $autoLogonBlock = @"
            <AutoLogon>
                <Password><Value></Value><PlainText>true</PlainText></Password>
                <Enabled>true</Enabled>
                <Username>$safeUserName</Username>
            </AutoLogon>
"@
        }
        $blankPasswordCommands = @"
                <RunSynchronousCommand wcm:action="add"><Order>4</Order><Path>reg add "HKLM\SYSTEM\CurrentControlSet\Control\Lsa" /v LimitBlankPasswordUse /t REG_DWORD /d 0 /f</Path><Description>Allow blank password only inside private VM</Description></RunSynchronousCommand>
                <RunSynchronousCommand wcm:action="add"><Order>5</Order><Path>reg add "HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp" /v UserAuthentication /t REG_DWORD /d 0 /f</Path><Description>Blank password RDP compatibility</Description></RunSynchronousCommand>
"@
    }
    $hideLocal = if ($GuestAccountMode -eq 'Manual') { 'false' } else { 'true' }
    return @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
    <settings pass="windowsPE">
        <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
            <SetupUILanguage><UILanguage>zh-CN</UILanguage></SetupUILanguage>
            <InputLocale>zh-CN</InputLocale><SystemLocale>zh-CN</SystemLocale><UILanguage>zh-CN</UILanguage><UserLocale>zh-CN</UserLocale>
        </component>
        <component name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
            <DiskConfiguration>
                <Disk wcm:action="add">
                    <CreatePartitions>
                        <CreatePartition wcm:action="add"><Order>1</Order><Size>260</Size><Type>EFI</Type></CreatePartition>
                        <CreatePartition wcm:action="add"><Order>2</Order><Size>16</Size><Type>MSR</Type></CreatePartition>
                        <CreatePartition wcm:action="add"><Order>3</Order><Extend>true</Extend><Type>Primary</Type></CreatePartition>
                    </CreatePartitions>
                    <ModifyPartitions>
                        <ModifyPartition wcm:action="add"><Format>FAT32</Format><Label>System</Label><Order>1</Order><PartitionID>1</PartitionID></ModifyPartition>
                        <ModifyPartition wcm:action="add"><Format>NTFS</Format><Label>Windows</Label><Letter>C</Letter><Order>2</Order><PartitionID>3</PartitionID></ModifyPartition>
                    </ModifyPartitions>
                    <DiskID>0</DiskID><WillWipeDisk>true</WillWipeDisk>
                </Disk>
                <WillShowUI>OnError</WillShowUI>
            </DiskConfiguration>
            <DynamicUpdate><Enable>false</Enable><WillShowUI>OnError</WillShowUI></DynamicUpdate>
            <ImageInstall><OSImage>
                <InstallFrom><MetaData wcm:action="add"><Key>$imageKey</Key><Value>$imageValue</Value></MetaData></InstallFrom>
                <InstallTo><DiskID>0</DiskID><PartitionID>3</PartitionID></InstallTo><WillShowUI>OnError</WillShowUI>
            </OSImage></ImageInstall>
            <UserData><AcceptEula>true</AcceptEula><FullName>Muse</FullName><Organization>MuseWindowsVM</Organization><ProductKey><Key>$safeProductKey</Key><WillShowUI>Never</WillShowUI></ProductKey></UserData>
        </component>
    </settings>
    <settings pass="specialize">
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
            <ComputerName>$safeComputerName</ComputerName><TimeZone>$safeTimeZone</TimeZone>
        </component>
        <component name="Microsoft-Windows-Deployment" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
            <RunSynchronous>
                <RunSynchronousCommand wcm:action="add"><Order>1</Order><Path>reg add "HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server" /v fDenyTSConnections /t REG_DWORD /d 0 /f</Path><Description>Enable RDP</Description></RunSynchronousCommand>
                <RunSynchronousCommand wcm:action="add"><Order>2</Order><Path>netsh advfirewall firewall add rule name="Muse RDP private networks" dir=in action=allow protocol=TCP localport=3389 remoteip=100.64.0.0/10</Path><Description>RDP only from Tailscale CGNAT range</Description></RunSynchronousCommand>
                <RunSynchronousCommand wcm:action="add"><Order>3</Order><Path>net accounts /maxpwage:unlimited</Path><Description>Password never expires</Description></RunSynchronousCommand>
$blankPasswordCommands
            </RunSynchronous>
        </component>
    </settings>
    <settings pass="oobeSystem">
        <component name="Microsoft-Windows-International-Core" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
            <InputLocale>zh-CN</InputLocale><SystemLocale>zh-CN</SystemLocale><UILanguage>zh-CN</UILanguage><UserLocale>zh-CN</UserLocale>
        </component>
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
$accountBlock
$autoLogonBlock
            <OOBE>
                <HideEULAPage>true</HideEULAPage><HideLocalAccountScreen>$hideLocal</HideLocalAccountScreen><HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
                <HideOnlineAccountScreens>true</HideOnlineAccountScreens><HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
                <NetworkLocation>Work</NetworkLocation><ProtectYourPC>3</ProtectYourPC><UnattendEnableRetailDemo>false</UnattendEnableRetailDemo>
            </OOBE>
            <FirstLogonCommands>
                <SynchronousCommand wcm:action="add"><Order>1</Order><CommandLine>powercfg /change standby-timeout-ac 0</CommandLine><Description>Disable sleep</Description></SynchronousCommand>
                <SynchronousCommand wcm:action="add"><Order>2</Order><CommandLine>powercfg /change monitor-timeout-ac 0</CommandLine><Description>Keep console available</Description></SynchronousCommand>
            </FirstLogonCommands>
        </component>
    </settings>
</unattend>
"@
}

function Resolve-Oscdimg {
    $command = Get-Command 'oscdimg.exe' -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    $adkPath = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe'
    if (Test-Path -LiteralPath $adkPath) { return $adkPath }
    throw 'Unattend 模式需要微软 Windows ADK 部署工具中的 oscdimg.exe，用于把 autounattend.xml 放到本地重打包安装介质根目录。请安装官方 ADK，或在 config.local.ps1 改为 WindowsInstallMode=Manual。ADK：https://learn.microsoft.com/windows-hardware/get-started/adk-install'
}

function New-BootableAnswerIso {
    param([string]$Xml, [string]$OfficialIsoPath, [string]$WorkingDirectory, [string]$IsoPath)
    $oscdimg = Resolve-Oscdimg
    $mediaDirectory = Join-Path $WorkingDirectory 'setup-media'
    if (Test-Path -LiteralPath $mediaDirectory) { Remove-Item -LiteralPath $mediaDirectory -Recurse -Force -ErrorAction Stop }
    New-Item -ItemType Directory -Path $mediaDirectory -Force | Out-Null
    $mounted = $null
    try {
        $mounted = Mount-DiskImage -ImagePath $OfficialIsoPath -PassThru -ErrorAction Stop
        $volume = $mounted | Get-Volume
        $root = Resolve-MuseDriveRoot -DriveLetter ([string]$volume.DriveLetter)
        Copy-Item -Path (Join-Path $root '*') -Destination $mediaDirectory -Recurse -Force -ErrorAction Stop
    } finally {
        if ($mounted) { Dismount-DiskImage -ImagePath $OfficialIsoPath -ErrorAction SilentlyContinue | Out-Null }
    }
    $xmlPath = Join-Path $mediaDirectory 'autounattend.xml'
    [IO.File]::WriteAllText($xmlPath, $Xml, (New-Object System.Text.UTF8Encoding($true)))
    $biosBoot = Join-Path $mediaDirectory 'boot\etfsboot.com'
    # Hyper-V Gen2 无人值守启动必须使用免“按任意键”提示的 UEFI 启动镜像；
    # efisys.bin 会等待按键，超时后固件报 “The boot loader failed”。
    $efiBoot = Join-Path $mediaDirectory 'efi\microsoft\boot\efisys_noprompt.bin'
    if (-not (Test-Path -LiteralPath $efiBoot)) { $efiBoot = Join-Path $mediaDirectory 'efi\microsoft\boot\efisys.bin' }
    if (-not (Test-Path -LiteralPath $biosBoot) -or -not (Test-Path -LiteralPath $efiBoot)) {
        throw '官方 ISO 缺少 BIOS/UEFI 启动文件，已停止重打包。请使用微软官方 Windows 11 ISO。'
    }
    if (Test-Path -LiteralPath $IsoPath) { Remove-Item -LiteralPath $IsoPath -Force -ErrorAction Stop }
    $bootData = "2#p0,e,b`"$biosBoot`"#pEF,e,b`"$efiBoot`""
    $oscdimgStdout = Join-Path $WorkingDirectory 'oscdimg.stdout.log'
    $oscdimgStderr = Join-Path $WorkingDirectory 'oscdimg.stderr.log'
    $oscdimgArguments = @("-bootdata:$bootData", '-o', '-m', '-u2', '-udfver102', "`"$mediaDirectory`"", "`"$IsoPath`"")
    $oscdimgProcess = Start-Process -FilePath $oscdimg -ArgumentList $oscdimgArguments -NoNewWindow -Wait -PassThru -RedirectStandardOutput $oscdimgStdout -RedirectStandardError $oscdimgStderr -ErrorAction Stop
    $oscdimgExitCode = $oscdimgProcess.ExitCode
    if ($oscdimgExitCode -ne 0 -or -not (Test-Path -LiteralPath $IsoPath)) {
        $logTail = @($oscdimgStdout, $oscdimgStderr) | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { Get-Content -LiteralPath $_ -Tail 20 -ErrorAction SilentlyContinue } | Out-String
        throw "oscdimg 重打包失败，退出代码 $oscdimgExitCode。日志：$oscdimgStdout；$oscdimgStderr。$logTail"
    }
}

try {
    Assert-Administrator
    if (-not $ConfigPath) {
        $local = Join-Path (Split-Path -Parent $PSScriptRoot) 'config.local.ps1'
        $ConfigPath = if (Test-Path -LiteralPath $local) { $local } else { Join-Path (Split-Path -Parent $PSScriptRoot) 'config.example.ps1' }
    }
    if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "配置文件不存在：$ConfigPath" }
    $invocationOverrides = @{}
    foreach ($key in $PSBoundParameters.Keys) { $invocationOverrides[$key] = $PSBoundParameters[$key] }
    . $ConfigPath
    foreach ($key in $invocationOverrides.Keys) { Set-Variable -Name $key -Value $invocationOverrides[$key] -Scope Local }
    if (-not $WindowsIsoPath) { $WindowsIsoPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'Windows.iso' }
    if ($WindowsIsoPath -notlike '*.iso') { throw "WindowsIsoPath 必须指向 .iso 文件：$WindowsIsoPath" }
    if ($VmName -notmatch '^[A-Za-z0-9-]{1,15}$') { throw 'VmName 需为 1 到 15 位字母、数字或连字符，以同时满足 Windows ComputerName 要求。' }
    if ($GuestAccountMode -notin @('Manual', 'Blank')) { throw 'GuestAccountMode 只能是 Manual 或 Blank。' }
    if (-not $WindowsInstallMode) { $WindowsInstallMode = 'Unattend' }
    if ($WindowsInstallMode -notin @('Unattend', 'Manual')) { throw 'WindowsInstallMode 只能是 Unattend 或 Manual。' }
    if ($WindowsInstallMode -eq 'Manual' -and $GuestAccountMode -eq 'Blank') {
        throw "Manual 安装不会自动创建 Blank 账户。请同时设置 GuestAccountMode='Manual' 和 EnableAutoLogon=`$false；先用 -NoStart 创建，完成 OOBE 后在 Configure 阶段传入凭据。"
    }
    if ($GuestAccountMode -eq 'Manual' -and $EnableAutoLogon) { throw 'Manual 模式不保存密码，因此不能自动配置自动登录。请关闭 EnableAutoLogon 或明确选择 Blank。' }
    if ($CpuPercent -lt 1 -or $CpuPercent -gt 100 -or $CpuCount -lt 0) { throw 'CPU 配置无效。' }
    if ($MemoryGB -lt 4 -or $StorageGB -lt 64 -or $GpuPercent -lt 0 -or $GpuPercent -gt 100 -or $HostMinimumFreeMemoryGB -lt 0) { throw '内存、存储、主机保留内存或 GPU 配置无效。' }
    if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) { throw 'Hyper-V PowerShell 模块不可用。请先运行 install.ps1 启用 Hyper-V。' }
    if (-not $GuestDnsServers -or $GuestDnsServers.Count -eq 0) { $GuestDnsServers = @('1.1.1.1', '8.8.8.8') }
    $networkPlan = Get-MuseNetworkPlan -NatPrefix $NatPrefix -HostNatAddress $HostNatAddress -GuestIpAddress $GuestIpAddress -DnsServers $GuestDnsServers

    $hardware = Test-HardwareRoute
    $hostMemoryGB = (Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB
    if ($MemoryGB -gt ([Math]::Floor($hostMemoryGB) - $HostMinimumFreeMemoryGB)) { throw '虚拟机内存会给主机留下过少内存，已停止。' }
    $memoryPreflight = $null
    if (-not $NoStart -or $ValidateOnly) {
        $memoryPreflight = Assert-MuseMemoryStartAvailable -RequestedBytes ([uint64]$MemoryGB * 1GB) -HostReserveBytes ([uint64]$HostMinimumFreeMemoryGB * 1GB) -ExcludeVmName $VmName
    }
    $logical = [int]$hardware.LogicalProcessors
    $effectiveCpu = if ($CpuCount -gt 0) { $CpuCount } else { [Math]::Max(1, [int][Math]::Floor($logical * $CpuPercent / 100.0)) }
    if ($effectiveCpu -gt $logical) { throw 'CpuCount 超过主机逻辑处理器数。' }
    $selectedImage = Test-WindowsIso -Path $WindowsIsoPath -ImageName $WindowsImageName
    # 自动应答文件必须使用 ISO 中的真实版本名，不能写入 auto。
    $WindowsImageName = $selectedImage.ImageName
    $WindowsImageIndex = [int]$selectedImage.ImageIndex
    $oscdimgPath = if ($WindowsInstallMode -eq 'Unattend') { Resolve-Oscdimg } else { $null }

    if ($ValidateOnly) {
        [ordered]@{
            Success = $true
            Cpu = $hardware.CpuName
            LogicalProcessors = $logical
            EffectiveVmCpu = $effectiveCpu
            Gpu = $hardware.GpuName
            NvidiaDriverVersion = $hardware.DriverVersion
            WindowsImage = $selectedImage.ImageName
            MemoryGB = $MemoryGB
            StorageGB = $StorageGB
            GpuPercent = $GpuPercent
            HyperV = 'Available'
            HyperVAvailable = $hardware.HyperVAvailable
            VirtualizationFirmwareEnabled = $hardware.VirtualizationFirmwareEnabled
            FirmwareFlagPolicy = 'Informational only; operational Hyper-V is authoritative'
            WindowsInstallMode = $WindowsInstallMode
            OscdimgPath = $oscdimgPath
            NatPrefix = $networkPlan.NatPrefix
            HostNatAddress = $networkPlan.HostAddress
            GuestIpAddress = $networkPlan.GuestAddress
            AvailableMemoryBytes = if ($memoryPreflight) { $memoryPreflight.AvailableBytes } else { $null }
        } | ConvertTo-Json -Compress
        exit 0
    }
    if (Get-VM -Name $VmName -ErrorAction SilentlyContinue) { throw "同名虚拟机 $VmName 已存在。为避免覆盖数据，已停止。" }

    New-Item -ItemType Directory -Path $VmStoragePath -Force | Out-Null
    $vhdPath = Join-Path $VmStoragePath ($VmName + '.vhdx')
    if (Test-Path -LiteralPath $vhdPath) { throw "虚拟硬盘已存在：$vhdPath。未覆盖。" }
    New-PrivateNetwork -NetworkPlan $networkPlan
    $vm = New-VM -Name $VmName -Generation 2 -MemoryStartupBytes ([uint64]$MemoryGB * 1GB) `
        -NewVHDPath $vhdPath -NewVHDSizeBytes ([uint64]$StorageGB * 1GB) -SwitchName $VmSwitchName -ErrorAction Stop
    Set-VMMemory -VMName $VmName -DynamicMemoryEnabled $false -ErrorAction Stop
    Set-VMProcessor -VMName $VmName -Count $effectiveCpu -Reserve 0 -Maximum 100 -RelativeWeight 100 -ErrorAction Stop
    Set-VM -VMName $VmName -CheckpointType Disabled -AutomaticCheckpointsEnabled $false -ErrorAction Stop
    Set-VMFirmware -VMName $VmName -EnableSecureBoot On -SecureBootTemplate MicrosoftWindows -ErrorAction Stop
    Set-VMKeyProtector -VMName $VmName -NewLocalKeyProtector -ErrorAction Stop
    Enable-VMTPM -VMName $VmName -ErrorAction Stop
    $gpuResult = Set-MuseGpuPartition -VmName $VmName -GpuPercent $GpuPercent -PartitionableGpu $hardware.PartitionableGpu

    $setupIso = $WindowsIsoPath
    if ($WindowsInstallMode -eq 'Unattend') {
        $setupIso = Join-Path $VmStoragePath 'MuseWindowsVM-Setup.iso'
        $xml = New-UnattendXml
        New-BootableAnswerIso -Xml $xml -OfficialIsoPath $WindowsIsoPath -WorkingDirectory $VmStoragePath -IsoPath $setupIso
    }
    $bootDvd = Add-VMDvdDrive -VMName $VmName -Path $setupIso -Passthru -ErrorAction Stop
    Set-VMFirmware -VMName $VmName -FirstBootDevice $bootDvd -ErrorAction Stop
    Set-VMHost -EnableEnhancedSessionMode $true -ErrorAction Stop
    Get-VMIntegrationService -VMName $VmName | Where-Object { $_.Name -match '来宾服务接口|Guest Service Interface' } | Enable-VMIntegrationService -ErrorAction SilentlyContinue
    if (-not $NoStart) {
        Assert-MuseMemoryStartAvailable -RequestedBytes ([uint64]$MemoryGB * 1GB) -HostReserveBytes ([uint64]$HostMinimumFreeMemoryGB * 1GB) -ExcludeVmName $VmName | Out-Null
        Start-VM -Name $VmName -ErrorAction Stop | Out-Null
    }
    [ordered]@{
        Success = $true
        VmName = $VmName
        Generation = 2
        CpuCount = $effectiveCpu
        MemoryGB = $MemoryGB
        StorageGB = $StorageGB
        DynamicVhd = $true
        GpuPercent = $GpuPercent
        GpuVramBytes = $gpuResult.VramBytes
        GpuResourceQuota = $gpuResult.ResourceQuota
        WindowsInstallMode = $WindowsInstallMode
        NatPrefix = $networkPlan.NatPrefix
        GuestIpAddress = $networkPlan.GuestAddress
        Started = -not $NoStart
        NextStep = 'Windows 安装完成后配置客户机静态网络、驱动、控制面板和 Tailscale；账户登录由使用者完成。'
    } | ConvertTo-Json -Compress
} catch {
    Write-Error $_.Exception.Message -ErrorAction Stop
}
