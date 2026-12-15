[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$ConfigPath,
    [switch]$ValidateOnly,
    [switch]$NoStart
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Assert-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw '请以管理员身份运行安装脚本。'
    }
}

function Test-HardwareRoute {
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
    $partitionable = Get-VMHostPartitionableGpu -ErrorAction Stop | Where-Object { $_.Name -match 'VEN_10DE' } | Select-Object -First 1
    if (-not $partitionable) { throw 'NVIDIA 显卡或当前驱动不支持 GPU-PV，无法继续。' }
    return [pscustomobject]@{
        CpuName = $cpu.Name
        LogicalProcessors = [int]$cpu.NumberOfLogicalProcessors
        GpuName = $nvidia.Name
        DriverVersion = $nvidia.DriverVersion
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
        $root = $volume.DriveLetter + ':\'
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
    $switch = Get-VMSwitch -Name $VmSwitchName -ErrorAction SilentlyContinue
    if (-not $switch) {
        $switch = New-VMSwitch -Name $VmSwitchName -SwitchType Internal -ErrorAction Stop
    }
    if ($switch.SwitchType -ne 'Internal' -and $switch.SwitchType -ne 'Private') {
        throw "虚拟交换机 $VmSwitchName 已存在但不是 Internal/Private，停止以免改动现有网络。"
    }
    $interfaceAlias = "vEthernet ($VmSwitchName)"
    $existingAddress = Get-NetIPAddress -InterfaceAlias $interfaceAlias -IPAddress $HostNatAddress -ErrorAction SilentlyContinue
    if (-not $existingAddress) {
        New-NetIPAddress -InterfaceAlias $interfaceAlias -IPAddress $HostNatAddress -PrefixLength 24 -ErrorAction Stop | Out-Null
    }
    $nat = Get-NetNat -Name $NatName -ErrorAction SilentlyContinue
    if (-not $nat) {
        $conflict = Get-NetNat -ErrorAction SilentlyContinue | Where-Object { $_.InternalIPInterfaceAddressPrefix -eq $NatPrefix }
        if ($conflict) { throw "NAT 网段 $NatPrefix 已被其他 NetNat 使用，请修改 NatPrefix。" }
        New-NetNat -Name $NatName -InternalIPInterfaceAddressPrefix $NatPrefix -ErrorAction Stop | Out-Null
    }
}

function New-UnattendXml {
    $safeComputerName = [Security.SecurityElement]::Escape($VmName)
    $safeImageName = [Security.SecurityElement]::Escape($WindowsImageName)
    $safeUserName = [Security.SecurityElement]::Escape($GuestUserName)
    $safeTimeZone = [Security.SecurityElement]::Escape($TimeZone)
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
                        <ModifyPartition wcm:action="add"><Active>true</Active><Format>FAT32</Format><Label>System</Label><Order>1</Order><PartitionID>1</PartitionID></ModifyPartition>
                        <ModifyPartition wcm:action="add"><Format>NTFS</Format><Label>Windows</Label><Letter>C</Letter><Order>2</Order><PartitionID>3</PartitionID></ModifyPartition>
                    </ModifyPartitions>
                    <DiskID>0</DiskID><WillWipeDisk>true</WillWipeDisk>
                </Disk>
                <WillShowUI>OnError</WillShowUI>
            </DiskConfiguration>
            <DynamicUpdate><Enable>false</Enable><WillShowUI>OnError</WillShowUI></DynamicUpdate>
            <ImageInstall><OSImage>
                <InstallFrom><MetaData wcm:action="add"><Key>/IMAGE/NAME</Key><Value>$safeImageName</Value></MetaData></InstallFrom>
                <InstallTo><DiskID>0</DiskID><PartitionID>3</PartitionID></InstallTo><WillShowUI>OnError</WillShowUI>
            </OSImage></ImageInstall>
            <UserData><AcceptEula>true</AcceptEula><FullName>Muse</FullName><Organization>MuseWindowsVM</Organization></UserData>
        </component>
    </settings>
    <settings pass="specialize">
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
            <ComputerName>$safeComputerName</ComputerName><TimeZone>$safeTimeZone</TimeZone>
        </component>
        <component name="Microsoft-Windows-Deployment" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
            <RunSynchronous>
                <RunSynchronousCommand wcm:action="add"><Order>1</Order><Path>reg add "HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server" /v fDenyTSConnections /t REG_DWORD /d 0 /f</Path><Description>Enable RDP</Description></RunSynchronousCommand>
                <RunSynchronousCommand wcm:action="add"><Order>2</Order><Path>netsh advfirewall firewall add rule name="Muse RDP Tailscale only" dir=in action=allow protocol=TCP localport=3389 remoteip=100.64.0.0/10</Path><Description>RDP only from Tailscale CGNAT range</Description></RunSynchronousCommand>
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

function New-AnswerIso {
    param([string]$Xml, [string]$WorkingDirectory, [string]$IsoPath)
    $sourceDirectory = Join-Path $WorkingDirectory 'answer-iso'
    New-Item -ItemType Directory -Path $sourceDirectory -Force | Out-Null
    $xmlPath = Join-Path $sourceDirectory 'autounattend.xml'
    [IO.File]::WriteAllText($xmlPath, $Xml, (New-Object System.Text.UTF8Encoding($true)))
    $builderSource = @'
using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
public static class MuseIsoBuilder {
    public static void Build(string source, string isoPath, string volume) {
        Type type = Type.GetTypeFromProgID("IMAPI2FS.MsftFileSystemImage");
        if (type == null) throw new InvalidOperationException("Windows IMAPI2FS is unavailable.");
        object image = Activator.CreateInstance(type);
        type.InvokeMember("FileSystemsToCreate", BindingFlags.SetProperty, null, image, new object[]{3});
        type.InvokeMember("VolumeName", BindingFlags.SetProperty, null, image, new object[]{volume});
        object root = type.InvokeMember("Root", BindingFlags.GetProperty, null, image, null);
        root.GetType().InvokeMember("AddTree", BindingFlags.InvokeMethod, null, root, new object[]{source, false});
        object result = type.InvokeMember("CreateResultImage", BindingFlags.InvokeMethod, null, image, null);
        object streamObject = result.GetType().InvokeMember("ImageStream", BindingFlags.GetProperty, null, result, null);
        IStream stream = (IStream)streamObject;
        FileStream output = File.Create(isoPath);
        try {
            byte[] buffer = new byte[1048576];
            IntPtr readCount = Marshal.AllocHGlobal(4);
            try {
                while (true) {
                    Marshal.WriteInt32(readCount, 0);
                    stream.Read(buffer, buffer.Length, readCount);
                    int count = Marshal.ReadInt32(readCount);
                    if (count <= 0) break;
                    output.Write(buffer, 0, count);
                }
            } finally { Marshal.FreeHGlobal(readCount); }
        } finally { output.Close(); }
        Marshal.FinalReleaseComObject(streamObject);
        Marshal.FinalReleaseComObject(result);
        Marshal.FinalReleaseComObject(image);
    }
}
'@
    Add-Type -TypeDefinition $builderSource -Language CSharp -ErrorAction Stop
    [MuseIsoBuilder]::Build($sourceDirectory, $IsoPath, 'MUSEVM')
}

try {
    Assert-Administrator
    if (-not $ConfigPath) {
        $local = Join-Path (Split-Path -Parent $PSScriptRoot) 'config.local.ps1'
        $ConfigPath = if (Test-Path -LiteralPath $local) { $local } else { Join-Path (Split-Path -Parent $PSScriptRoot) 'config.example.ps1' }
    }
    if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "配置文件不存在：$ConfigPath" }
    . $ConfigPath
    if ($VmName -notmatch '^[A-Za-z0-9-]{1,15}$') { throw 'VmName 需为 1 到 15 位字母、数字或连字符，以同时满足 Windows ComputerName 要求。' }
    if ($GuestAccountMode -notin @('Manual', 'Blank')) { throw 'GuestAccountMode 只能是 Manual 或 Blank。' }
    if ($GuestAccountMode -eq 'Manual' -and $EnableAutoLogon) { throw 'Manual 模式不保存密码，因此不能自动配置自动登录。请关闭 EnableAutoLogon 或明确选择 Blank。' }
    if ($CpuPercent -lt 1 -or $CpuPercent -gt 100 -or $CpuCount -lt 0) { throw 'CPU 配置无效。' }
    if ($MemoryGB -lt 4 -or $StorageGB -lt 64 -or $GpuPercent -lt 0 -or $GpuPercent -gt 100) { throw '内存、存储或 GPU 配置无效。' }
    if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) { throw 'Hyper-V PowerShell 模块不可用。请先运行 install.ps1 启用 Hyper-V。' }

    $hardware = Test-HardwareRoute
    $hostMemoryGB = (Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB
    if ($MemoryGB -gt ([Math]::Floor($hostMemoryGB) - $HostMinimumFreeMemoryGB)) { throw '虚拟机内存会给主机留下过少内存，已停止。' }
    $logical = [int]$hardware.LogicalProcessors
    $effectiveCpu = if ($CpuCount -gt 0) { $CpuCount } else { [Math]::Max(1, [int][Math]::Floor($logical * $CpuPercent / 100.0)) }
    if ($effectiveCpu -gt $logical) { throw 'CpuCount 超过主机逻辑处理器数。' }
    $selectedImage = Test-WindowsIso -Path $WindowsIsoPath -ImageName $WindowsImageName
    # 自动应答文件必须使用 ISO 中的真实版本名，不能写入 auto。
    $WindowsImageName = $selectedImage.ImageName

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
        } | ConvertTo-Json -Compress
        exit 0
    }
    if (Get-VM -Name $VmName -ErrorAction SilentlyContinue) { throw "同名虚拟机 $VmName 已存在。为避免覆盖数据，已停止。" }

    New-Item -ItemType Directory -Path $VmStoragePath -Force | Out-Null
    $vhdPath = Join-Path $VmStoragePath ($VmName + '.vhdx')
    if (Test-Path -LiteralPath $vhdPath) { throw "虚拟硬盘已存在：$vhdPath。未覆盖。" }
    New-PrivateNetwork
    $vm = New-VM -Name $VmName -Generation 2 -MemoryStartupBytes ([uint64]$MemoryGB * 1GB) `
        -NewVHDPath $vhdPath -NewVHDSizeBytes ([uint64]$StorageGB * 1GB) -SwitchName $VmSwitchName -ErrorAction Stop
    Set-VMMemory -VMName $VmName -DynamicMemoryEnabled $false -ErrorAction Stop
    Set-VMProcessor -VMName $VmName -Count $effectiveCpu -Reserve 0 -Maximum 100 -RelativeWeight 100 -ErrorAction Stop
    Set-VM -VMName $VmName -CheckpointType Disabled -AutomaticCheckpointsEnabled $false -ErrorAction Stop
    Set-VMFirmware -VMName $VmName -EnableSecureBoot On -SecureBootTemplate MicrosoftWindows -ErrorAction Stop
    Set-VMKeyProtector -VMName $VmName -NewLocalKeyProtector -ErrorAction Stop
    Enable-VMTPM -VMName $VmName -ErrorAction Stop
    if ($GpuPercent -gt 0) {
        Add-VMGpuPartitionAdapter -VMName $VmName -ErrorAction Stop
        $quota = [uint64]($GpuPercent * 10000000)
        Set-VMGpuPartitionAdapter -VMName $VmName `
            -MinPartitionVRAM 0 -MaxPartitionVRAM $quota -OptimalPartitionVRAM $quota `
            -MinPartitionEncode 0 -MaxPartitionEncode $quota -OptimalPartitionEncode $quota `
            -MinPartitionDecode 0 -MaxPartitionDecode $quota -OptimalPartitionDecode $quota `
            -MinPartitionCompute 0 -MaxPartitionCompute $quota -OptimalPartitionCompute $quota -ErrorAction Stop
    }

    $answerIso = Join-Path $VmStoragePath 'MuseWindowsVM-Answer.iso'
    $xml = New-UnattendXml
    New-AnswerIso -Xml $xml -WorkingDirectory $VmStoragePath -IsoPath $answerIso
    $bootDvd = Add-VMDvdDrive -VMName $VmName -Path $WindowsIsoPath -Passthru -ErrorAction Stop
    Add-VMDvdDrive -VMName $VmName -Path $answerIso -ErrorAction Stop | Out-Null
    Set-VMFirmware -VMName $VmName -FirstBootDevice $bootDvd -ErrorAction Stop
    Set-VMHost -EnableEnhancedSessionMode $true -ErrorAction Stop
    Get-VMIntegrationService -VMName $VmName | Where-Object { $_.Name -match '来宾服务接口|Guest Service Interface' } | Enable-VMIntegrationService -ErrorAction SilentlyContinue
    if (-not $NoStart) { Start-VM -Name $VmName -ErrorAction Stop | Out-Null }
    [ordered]@{
        Success = $true
        VmName = $VmName
        Generation = 2
        CpuCount = $effectiveCpu
        MemoryGB = $MemoryGB
        StorageGB = $StorageGB
        DynamicVhd = $true
        GpuPercent = $GpuPercent
        Started = -not $NoStart
        NextStep = 'Windows 安装完成后，安装匹配驱动、控制面板和 Tailscale；账户登录由使用者完成。'
    } | ConvertTo-Json -Compress
} catch {
    Write-Error $_.Exception.Message -ErrorAction Stop
}
