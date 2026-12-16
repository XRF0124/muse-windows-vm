[CmdletBinding()]
param(
    [ValidateSet('Auto', 'Configure', 'Controller', 'Doctor', 'ResumeAfterTailscale', 'Report', 'TailscaleLink')]
    [string]$Stage = 'Auto',
    [string]$ConfigPath,
    [string]$WindowsIsoPath,
    [ValidateSet('Unattend', 'Manual')]
    [string]$WindowsInstallMode,
    [pscredential]$GuestCredential,
    [string]$DeploymentReportPath,
    [switch]$SkipTailscale,
    [switch]$NoStart,
    [switch]$ValidateOnly
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function New-MusePassword {
    $bytes = New-Object byte[] 18
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($bytes) } finally { $random.Dispose() }
    return ([Convert]::ToBase64String($bytes).Replace('+', 'A').Replace('/', 'B') + 'a1!')
}

function Convert-MuseSecureString {
    param([Parameter(Mandatory = $true)][Security.SecureString]$Secure)
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        if ($bstr -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }
}

function New-MuseInitialGuestCredential {
    param([string]$Mode, [string]$UserName, [string]$Password)
    if ([string]::IsNullOrEmpty($Password)) {
        if ($Mode -ne 'Blank') {
            throw '当前没有可用的 Guest 凭据。Manual 模式请通过 -GuestCredential 只读入内存；不要写入配置文件或仓库。'
        }
        # PowerShell Direct 首次连接无人值守创建的空密码账户时，必须使用真正为空的 SecureString。
        # ConvertTo-SecureString -String '' 在 Windows PowerShell 5.1 中会拒绝空字符串。
        $securePassword = New-Object System.Security.SecureString
    } else {
        $securePassword = ConvertTo-SecureString -String $Password -AsPlainText -Force
    }
    return New-Object System.Management.Automation.PSCredential($UserName, $securePassword)
}

function Write-MusePrivateText {
    param([string]$Path, [string]$Text)
    $parent = Split-Path -Parent $Path
    New-Item -ItemType Directory -Path $parent -Force | Out-Null
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($true)))
}

function Assert-MuseAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw '创建或配置虚拟机需要管理员 PowerShell；当前未更改系统或虚拟机。'
    }
}

function Assert-MuseHyperVReady {
    if (Get-Command Get-VMHost -ErrorAction SilentlyContinue) {
        try { Get-VMHost -ErrorAction Stop | Out-Null; return } catch { }
    }
    $features = @('Microsoft-Hyper-V-All', 'Microsoft-Hyper-V-Management-PowerShell')
    $changed = $false
    foreach ($feature in $features) {
        $state = Get-WindowsOptionalFeature -Online -FeatureName $feature -ErrorAction Stop
        if ($state.State -ne 'Enabled') {
            Enable-WindowsOptionalFeature -Online -FeatureName $feature -All -NoRestart -ErrorAction Stop | Out-Null
            $changed = $true
        }
    }
    if ($changed) {
        throw 'Hyper-V 功能已按需启用且未重启主机。请保存工作并由你自行重启 Windows，然后重新运行 install.ps1；脚本不会替你重启或注销。'
    }
    Import-Module Hyper-V -ErrorAction Stop
    try {
        Get-VMHost -ErrorAction Stop | Out-Null
    }
    catch {
        throw "Hyper-V 功能已安装，但管理模块或服务仍不可用：$($_.Exception.Message)。请检查管理员权限和 Hyper-V 服务；脚本未重启主机。"
    }
}

function Get-MuseRepositoryUrl {
    param([string]$SourceRoot, [string]$ConfiguredUrl)
    if ($ConfiguredUrl -and $ConfiguredUrl -notmatch '^<') { return $ConfiguredUrl.TrimEnd('/') }
    $git = Get-Command git.exe -ErrorAction SilentlyContinue
    if ($git) {
        $url = @(& $git.Source -C $SourceRoot config --get remote.origin.url 2>$null)
        $gitExitCode = $LASTEXITCODE
        if ($gitExitCode -eq 0 -and $url.Count -gt 0) {
            $url = ([string]$url[0]).Trim()
            if ($url -match '^git@github\.com:(.+)$') { $url = 'https://github.com/' + $Matches[1] }
            $url = $url.TrimEnd('/')
            if ($url.EndsWith('.git', [StringComparison]::OrdinalIgnoreCase)) { $url = $url.Substring(0, $url.Length - 4) }
            return $url
        }
    }
    return '<GitHub 仓库链接>'
}

function Get-MusePrivateState {
    param([string]$Directory, [string]$VmName)
    $path = Join-Path $Directory 'deployment-state.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $state = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($state.VmName -eq $VmName) { return $state }
    } catch { }
    return $null
}

function Save-MusePrivateState {
    param([string]$Directory, [hashtable]$State)
    $path = Join-Path $Directory 'deployment-state.json'
    Write-MusePrivateText -Path $path -Text ($State | ConvertTo-Json -Depth 6)
    return $path
}

function Save-MuseControllerResourceSettings {
    param([string]$RuntimePath)
    $path = Join-Path $RuntimePath 'resources.json'
    $settings = [ordered]@{
        CpuPercent = [int]$CpuPercent
        CpuCount = [int]$CpuCount
        MemoryGB = [int]$MemoryGB
        StorageGB = [int]$StorageGB
        GpuPercent = [int]$GpuPercent
    }
    Write-MusePrivateText -Path $path -Text ($settings | ConvertTo-Json -Compress)
    $readback = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($name in @('CpuPercent', 'CpuCount', 'MemoryGB', 'StorageGB', 'GpuPercent')) {
        if ([int]$readback.$name -ne [int]$settings[$name]) { throw "控制面板资源配置回读不一致：$name" }
    }
    return $path
}

function Wait-MuseGuestSession {
    param([string]$VmName, [pscredential]$Credential, [int]$TimeoutMinutes)
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $lastError = ''
    while ((Get-Date) -lt $deadline) {
        try {
            $session = New-PSSession -VMName $VmName -Credential $Credential -ErrorAction Stop
            $null = Invoke-Command -Session $session -ScriptBlock { $env:COMPUTERNAME } -ErrorAction Stop
            return $session
        } catch {
            $lastError = $_.Exception.Message
            if ($session) { Remove-PSSession $session -ErrorAction SilentlyContinue }
            $session = $null
            Start-Sleep -Seconds 15
        }
    }
    throw "等待 Windows 安装和 PowerShell Direct 就绪超时（$TimeoutMinutes 分钟）：$lastError。Manual 模式请先完成安装；不会自动强制关机或重装。"
}

function Set-MuseGuestNetworkAndIdentity {
    param($Session, $Plan, [string]$UserName, [securestring]$NewPassword, [bool]$EnableAutomaticLogon, [switch]$PreservePassword)
    $plainPassword = if ($null -ne $NewPassword) { Convert-MuseSecureString -Secure $NewPassword } else { $null }
    try {
        Invoke-Command -Session $Session -ScriptBlock {
            param($Network, $Name, $Password, $AutoLogon, $KeepPassword)
            $ErrorActionPreference = 'Stop'
            $adapter = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and -not $_.Virtual } | Select-Object -First 1
            if (-not $adapter) { $adapter = Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1 }
            if (-not $adapter) { throw '客户机没有可用网卡。' }
            Set-NetIPInterface -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -Dhcp Disabled -ErrorAction SilentlyContinue
            # 必须先添加静态地址再清理旧地址：Guest 在配置过程中若瞬间没有任何 IPv4 地址，
            # WinRM / PowerShell Direct 会话会以“正在关闭”断开，导致配置半途失败。
            $existingStatic = Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -IPAddress $Network.GuestAddress -ErrorAction SilentlyContinue
            if (-not $existingStatic) {
                New-NetIPAddress -InterfaceIndex $adapter.ifIndex -IPAddress $Network.GuestAddress -PrefixLength ([int]$Network.PrefixLength) -ErrorAction Stop | Out-Null
            }
            Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.IPAddress -ne '127.0.0.1' -and $_.IPAddress -ne $Network.GuestAddress } | Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
            Get-NetRoute -InterfaceIndex $adapter.ifIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
                Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
            New-NetRoute -InterfaceIndex $adapter.ifIndex -DestinationPrefix '0.0.0.0/0' -NextHop $Network.HostAddress -ErrorAction SilentlyContinue | Out-Null
            Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses @($Network.DnsServers) -ErrorAction Stop
            Set-NetConnectionProfile -InterfaceIndex $adapter.ifIndex -NetworkCategory Private -ErrorAction SilentlyContinue

            $rdpDenyKey = 'HKLM:\System\CurrentControlSet\Control\Terminal Server'
            New-ItemProperty -Path $rdpDenyKey -Name fDenyTSConnections -PropertyType DWord -Value 0 -Force | Out-Null
            $isBlankPassword = (-not $KeepPassword) -and [string]::IsNullOrEmpty([string]$Password)
            if (-not $KeepPassword) {
                if ($isBlankPassword) {
                    # Blank 模式按使用者要求保留空密码；net user 对本地账户设置真正空密码，
                    # 再放开 LimitBlankPasswordUse 以便 RDP / PowerShell Direct 可空密码登录。
                    $netOut = (& "$env:SystemRoot\System32\net.exe" user $Name '""' 2>&1 | Out-String).Trim()
                    if ($LASTEXITCODE -ne 0) { throw "设置空密码失败（net user 退出代码 $LASTEXITCODE）：$netOut" }
                } else {
                    $secure = ConvertTo-SecureString $Password -AsPlainText -Force
                    Set-LocalUser -Name $Name -Password $secure -ErrorAction Stop
                }
            }
            $winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
            if ($AutoLogon -and -not $KeepPassword) {
                Set-ItemProperty -Path $winlogon -Name AutoAdminLogon -Value '1'
                Set-ItemProperty -Path $winlogon -Name DefaultUserName -Value $Name
                Set-ItemProperty -Path $winlogon -Name DefaultPassword -Value ([string]$Password)
            } else {
                Set-ItemProperty -Path $winlogon -Name AutoAdminLogon -Value '0'
                Remove-ItemProperty -Path $winlogon -Name DefaultPassword -ErrorAction SilentlyContinue
            }
            $limitBlank = if ($isBlankPassword) { 0 } else { 1 }
            New-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' -Name LimitBlankPasswordUse -PropertyType DWord -Value $limitBlank -Force | Out-Null
            $userAuthentication = if ($isBlankPassword) { 0 } else { 1 }
            $rdpTcpKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp'
            New-ItemProperty -Path $rdpTcpKey -Name UserAuthentication -PropertyType DWord -Value $userAuthentication -Force | Out-Null
            $actualUserAuthentication = [int](Get-ItemProperty -Path $rdpTcpKey -Name UserAuthentication -ErrorAction Stop).UserAuthentication
            if ($actualUserAuthentication -ne $userAuthentication) {
                throw "NLA 回读不一致：期望 UserAuthentication=$userAuthentication，实际 $actualUserAuthentication。"
            }

            # 只清理本部署使用的确切规则名；不触碰其他防火墙规则。
            foreach ($ruleName in @('Muse RDP Tailscale only', 'Muse RDP private networks', 'Muse ICMP private networks')) {
                Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
            }
            New-NetFirewallRule -DisplayName 'Muse RDP private networks' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 3389 -RemoteAddress @($Network.HostAddress, '100.64.0.0/10') -Profile Any | Out-Null
            New-NetFirewallRule -DisplayName 'Muse ICMP private networks' -Direction Inbound -Action Allow -Protocol ICMPv4 -RemoteAddress @($Network.HostAddress, '100.64.0.0/10') -Profile Any | Out-Null
            [pscustomobject]@{
                Interface = $adapter.Name
                Address = $Network.GuestAddress
                RdpEnabled = $true
                PasswordConfigured = (-not $isBlankPassword)
                BlankPassword = $isBlankPassword
                PasswordPreserved = [bool]$KeepPassword
                UserAuthentication = $actualUserAuthentication
                LimitBlankPasswordUse = $limitBlank
            }
        } -ArgumentList $Plan, $UserName, $plainPassword, $EnableAutomaticLogon, [bool]$PreservePassword -ErrorAction Stop
    } finally {
        $plainPassword = $null
    }
}

function Convert-MuseTailscaleStatus {
    param([bool]$ServiceInstalled, [bool]$ServiceRunning, [object]$Status)
    $addresses = @()
    $online = $false
    if ($Status -and $Status.Self) {
        if ($Status.Self.TailscaleIPs) { $addresses = @($Status.Self.TailscaleIPs) }
        if ($Status.Self.PSObject.Properties.Name -contains 'Online') { $online = [bool]$Status.Self.Online }
    }
    if (-not $addresses.Count -and $Status -and $Status.TailscaleIPs) { $addresses = @($Status.TailscaleIPs) }
    $ipv4 = $addresses | Where-Object { $_ -match '^100\.\d{1,3}\.\d{1,3}\.\d{1,3}$' } | Select-Object -First 1
    $backendState = if ($Status) { [string]$Status.BackendState } else { 'Unknown' }
    $connected = [bool]($ServiceRunning -and $online -and $backendState -eq 'Running' -and $ipv4)
    [pscustomobject]@{
        ServiceInstalled = $ServiceInstalled
        ServiceRunning = $ServiceRunning
        BackendState = $backendState
        Online = $online
        Connected = $connected
        TailscaleIPv4 = [string]$ipv4
    }
}

function Get-MuseTailscaleState {
    param($Session)
    $guestState = Invoke-Command -Session $Session -ScriptBlock {
        $service = Get-Service -Name Tailscale -ErrorAction SilentlyContinue
        $executable = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
        if (-not (Test-Path -LiteralPath $executable)) { $executable = Join-Path ${env:ProgramFiles(x86)} 'Tailscale\tailscale.exe' }
        $status = $null
        if (Test-Path -LiteralPath $executable) {
            $raw = (& $executable status --json 2>$null | Out-String)
            try { $status = $raw | ConvertFrom-Json } catch { }
        }
        [pscustomobject]@{
            ServiceInstalled = [bool]$service
            ServiceRunning = [bool]($service -and $service.Status -eq 'Running')
            Status = $status
        }
    } -ErrorAction Stop
    return Convert-MuseTailscaleStatus -ServiceInstalled $guestState.ServiceInstalled -ServiceRunning $guestState.ServiceRunning -Status $guestState.Status
}

function Get-MuseTailscaleLoginLink {
    param($Session)
    # 在客户机里触发 Tailscale 登录并取回官方授权链接，供部署 AI 转发到聊天页面。
    # 只生成链接，绝不代替使用者登录，也不接触账号、密码或验证码。
    return Invoke-Command -Session $Session -ScriptBlock {
        $ErrorActionPreference = 'Stop'
        $executable = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
        if (-not (Test-Path -LiteralPath $executable)) { $executable = Join-Path ${env:ProgramFiles(x86)} 'Tailscale\tailscale.exe' }
        if (-not (Test-Path -LiteralPath $executable)) { throw '虚拟机里尚未找到 Tailscale CLI，请先完成 Auto 或 Configure 安装官方 MSI。' }
        $service = Get-Service -Name Tailscale -ErrorAction Stop
        if ($service.Status -ne 'Running') { Start-Service -Name Tailscale -ErrorAction Stop }

        function Read-MuseGuestTailscaleStatus {
            try {
                $raw = (& $executable status --json 2>$null | Out-String).Trim()
                if (-not $raw) { return $null }
                return ($raw | ConvertFrom-Json)
            } catch { return $null }
        }

        $status = Read-MuseGuestTailscaleStatus
        $backendState = if ($status) { [string]$status.BackendState } else { '' }
        $authUrl = if ($status -and $status.AuthURL) { [string]$status.AuthURL } else { '' }
        $triggered = $false
        if ($backendState -eq 'NeedsLogin' -and [string]::IsNullOrEmpty($authUrl)) {
            $logDirectory = 'C:\MuseSetup\Tailscale'
            New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
            $outLog = Join-Path $logDirectory 'login-out.txt'
            $errLog = Join-Path $logDirectory 'login-err.txt'
            Remove-Item -LiteralPath $outLog, $errLog -ErrorAction SilentlyContinue
            $loginProcess = Start-Process -FilePath $executable -ArgumentList 'login' -RedirectStandardOutput $outLog -RedirectStandardError $errLog -PassThru -WindowStyle Hidden
            $triggered = $true
            $deadline = (Get-Date).AddSeconds(25)
            while ((Get-Date) -lt $deadline) {
                Start-Sleep -Milliseconds 700
                $status = Read-MuseGuestTailscaleStatus
                if ($status) {
                    $backendState = [string]$status.BackendState
                    if ($status.AuthURL) { $authUrl = [string]$status.AuthURL; break }
                    if ($backendState -eq 'Running') { break }
                }
                foreach ($logPath in @($outLog, $errLog)) {
                    if (Test-Path -LiteralPath $logPath) {
                        $text = [IO.File]::ReadAllText($logPath)
                        $match = [regex]::Match($text, 'https://login\.tailscale\.com/[A-Za-z0-9/_\-\?=&]+')
                        if ($match.Success) { $authUrl = $match.Value; break }
                    }
                }
                if ($authUrl) { break }
            }
        }

        $ipv4 = ''
        $online = $false
        if ($status) {
            if ($status.Self) {
                $online = [bool]$status.Self.Online
                foreach ($ip in @($status.Self.TailscaleIPs)) {
                    if ([string]$ip -match '^100\.\d{1,3}\.\d{1,3}\.\d{1,3}$') { $ipv4 = [string]$ip; break }
                }
            }
        }
        [pscustomobject]@{
            Triggered = $triggered
            BackendState = $backendState
            AuthURL = $authUrl
            Connected = ($backendState -eq 'Running' -and $online -and -not [string]::IsNullOrEmpty($ipv4))
            TailscaleIPv4 = $ipv4
        }
    } -ErrorAction Stop
}

function Install-MuseTailscaleMsi {
    param($Session, [string]$SourceUrl, [string]$WorkingPath, [string]$ExpectedSha256)
    $downloadDirectory = Join-Path $WorkingPath 'downloads'
    New-Item -ItemType Directory -Path $downloadDirectory -Force | Out-Null
    $package = Join-Path $downloadDirectory 'tailscale-setup-amd64.msi'
    try {
        Invoke-WebRequest -UseBasicParsing -Uri $SourceUrl -OutFile $package -TimeoutSec 300 -ErrorAction Stop
    } catch {
        throw "Tailscale 官方 MSI 下载失败：$($_.Exception.Message)。不会回退到 EXE 或第三方安装包。"
    }
    $item = Get-Item -LiteralPath $package
    if ($item.Length -lt 1MB) { throw "Tailscale MSI 大小异常（$($item.Length) 字节），已停止安装。" }
    $signature = Get-AuthenticodeSignature -LiteralPath $package
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'Tailscale') {
        throw "Tailscale MSI 数字签名验收失败：$($signature.Status)。"
    }
    $hash = (Get-FileHash -LiteralPath $package -Algorithm SHA256).Hash
    if ($ExpectedSha256 -and $hash -ne $ExpectedSha256.ToUpperInvariant()) { throw 'Tailscale MSI 与配置的 SHA256 不一致。' }
    $guestPackage = 'C:\MuseSetup\Tailscale\tailscale-setup-amd64.msi'
    $transfer = Copy-MuseFileToGuestWithHash -Session $Session -SourcePath $package -DestinationPath $guestPackage -MaxAttempts 3
    $install = Invoke-Command -Session $Session -ScriptBlock {
        param($MsiPath)
        $log = 'C:\MuseSetup\Tailscale\msi-install.log'
        $arguments = @('/i', "`"$MsiPath`"", '/quiet', '/norestart', '/L*v', "`"$log`"")
        $process = Start-Process -FilePath msiexec.exe -ArgumentList $arguments -PassThru
        if (-not $process.WaitForExit(600000)) {
            try { $process.Kill() } catch { }
            throw 'Tailscale MSI 安装超过 10 分钟，已结束本次 msiexec；请查看客户机安装日志。'
        }
        if ($process.ExitCode -notin @(0, 3010, 1641)) { throw "Tailscale MSI 安装失败，msiexec 退出代码 $($process.ExitCode)，日志：$log" }
        $service = Get-Service -Name Tailscale -ErrorAction Stop
        if ($service.Status -ne 'Running') { Start-Service -Name Tailscale -ErrorAction Stop }
        [pscustomobject]@{ ExitCode = $process.ExitCode; ServiceRunning = $true; InstallLog = $log }
    } -ArgumentList $guestPackage -ErrorAction Stop
    [pscustomobject]@{
        PackageBytes = $item.Length
        Sha256 = $hash
        SignatureValid = $true
        TransferVerified = $transfer.Verified
        InstallExitCode = $install.ExitCode
        ServiceRunning = $install.ServiceRunning
    }
}

function New-MuseDeploymentReport {
    param($State, [string]$Directory, [string]$SourceRoot)
    $rootFull = [IO.Path]::GetFullPath($SourceRoot).TrimEnd('\')
    $reportFull = [IO.Path]::GetFullPath($Directory).TrimEnd('\')
    if ($reportFull -eq $rootFull -or $reportFull.StartsWith($rootFull + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw '私人报告目录不能位于公开仓库内。'
    }
    $ip = if ($State.TailscaleIPv4) { [string]$State.TailscaleIPv4 } else { '<100.x.x.x>' }
    $repository = if ($State.RepositoryUrl) { [string]$State.RepositoryUrl } else { '<GitHub 仓库链接>' }
    $mode = [string](Get-MusePropertyValue $State 'GuestAccountMode' '')
    if (-not $mode) { $mode = [string](Get-MusePropertyValue $State 'PasswordMode' '') }
    $isManual = ($mode -eq 'Manual')
    $storedPassword = Get-MusePropertyValue $State 'GuestPassword' $null
    $passwordText = if ($isManual -or $null -eq $storedPassword) { '' } else { [string]$storedPassword }
    if ($isManual) {
        $passwordDisplay = '密码由使用者自行保管（部署脚本未保存）'
        $passwordNote = 'Windows 密码由使用者自行保管（需要时由使用者另行提供）'
    } elseif ([string]::IsNullOrEmpty($passwordText)) {
        $passwordDisplay = '（空密码，直接回车）'
        $passwordNote = '密码为空（登录时直接回车）'
    } else {
        $passwordDisplay = $passwordText
        $passwordNote = '密码私聊单独给你'
    }
    $prompt = "我给你分了一台本地 Windows 虚拟机，仓库是 $repository，虚拟机 Tailscale 地址是 $ip，Windows 用户名是 $($State.GuestUserName)，$passwordNote，你先打开仓库读 docs/muse-setup.md，按手册把远程这一套一次配好：接 Tailscale 进同一个私有网络、远程桌面连进来截图实测能看屏幕点鼠标打字、配好新消息检测和断线自动重连，只操作这台虚拟机不碰我的主桌面，涉及登录扫码验证码付款停下来叫我，配完向我汇报结果。"
    $promptPath = Join-Path $Directory 'muse-connect-one-line.txt'
    $credentialPath = Join-Path $Directory 'muse-credentials.txt'
    Write-MusePrivateText -Path $promptPath -Text $prompt
    Write-MusePrivateText -Path $credentialPath -Text ("Windows 用户名：{0}`r`nWindows 密码：{1}`r`n此文件含私密信息，不得上传 GitHub。" -f $State.GuestUserName, $passwordDisplay)
    $complete = ($ip -match '^100\.\d{1,3}\.\d{1,3}\.\d{1,3}$' -and $repository -notmatch '^<' -and [bool]$State.TailscaleConnected -and [string]$State.GuestUserName)
    [pscustomobject]@{ PromptPath = $promptPath; CredentialPath = $credentialPath; Complete = $complete; Status = if ($complete) { 'Ready' } else { 'NeedsLoginOrRepository' } }
}

try {
    $sourceRoot = $PSScriptRoot
    $requiredScripts = @(
        'scripts\Common.ps1',
        'scripts\Doctor.ps1',
        'scripts\Create-VM.ps1',
        'scripts\Configure-Resources.ps1',
        'scripts\Install-Controller.ps1',
        'scripts\Install-GpuDriver.ps1',
        'src\VmController.cs'
    )
    foreach ($relativePath in $requiredScripts) {
        if (-not (Test-Path -LiteralPath (Join-Path $sourceRoot $relativePath) -PathType Leaf)) {
            throw "仓库文件不完整，缺少 $relativePath。请重新完整下载仓库，不要只复制 install.ps1。"
        }
    }
    if (-not $ConfigPath) {
        $local = Join-Path $sourceRoot 'config.local.ps1'
        $ConfigPath = if (Test-Path -LiteralPath $local) { $local } else { Join-Path $sourceRoot 'config.example.ps1' }
    }
    if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "配置文件不存在：$ConfigPath" }
    $invocationOverrides = @{}
    foreach ($key in $PSBoundParameters.Keys) { $invocationOverrides[$key] = $PSBoundParameters[$key] }
    . $ConfigPath
    foreach ($key in $invocationOverrides.Keys) { Set-Variable -Name $key -Value $invocationOverrides[$key] -Scope Local }
    if (-not $InstallTailscale) { $SkipTailscale = $true }
    . (Join-Path $PSScriptRoot 'scripts\Common.ps1')
    . (Join-Path $PSScriptRoot 'scripts\Doctor.ps1')
    if (-not $DeploymentReportPath -or [IO.Path]::IsPathRooted($DeploymentReportPath) -eq $false) {
        throw '请在 config.local.ps1 设置仓库外的绝对 DeploymentReportPath。'
    }
    $sourceRootFull = [IO.Path]::GetFullPath($sourceRoot).TrimEnd('\')
    $reportDirectoryFull = [IO.Path]::GetFullPath($DeploymentReportPath).TrimEnd('\')
    if ($reportDirectoryFull -eq $sourceRootFull -or $reportDirectoryFull.StartsWith($sourceRootFull + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'DeploymentReportPath 位于公开仓库内，已在写入任何密码或真实地址前停止。'
    }
    $networkPlan = Get-MuseNetworkPlan -NatPrefix $NatPrefix -HostNatAddress $HostNatAddress -GuestIpAddress $GuestIpAddress -DnsServers $GuestDnsServers
    $repositoryUrl = Get-MuseRepositoryUrl -SourceRoot $sourceRoot -ConfiguredUrl $RepositoryUrl
    $existingState = Get-MusePrivateState -Directory $DeploymentReportPath -VmName $VmName

    if ($Stage -eq 'Doctor') {
        $doctorTimestamp = Get-Date -Format 'yyyyMMdd-HHmmssfff'
        $doctorReportPath = Join-Path $DeploymentReportPath ("doctor-$doctorTimestamp.json")
        $doctorConfig = @{
            CpuPercent = [int]$CpuPercent
            CpuCount = [int]$CpuCount
            MemoryGB = [int]$MemoryGB
            StorageGB = [int]$StorageGB
            GpuPercent = [int]$GpuPercent
            HostMinimumFreeMemoryGB = [double]$HostMinimumFreeMemoryGB
            VmStoragePath = [string]$VmStoragePath
            VmSwitchName = [string]$VmSwitchName
            NatName = [string]$NatName
            GuestAccountMode = [string]$GuestAccountMode
            GuestUserName = [string]$GuestUserName
            EnableAutoLogon = [bool]$EnableAutoLogon
            GuestPassword = [string]$GuestPassword
        }
        $doctorReport = Get-MuseDoctorReport -VmName $VmName -NetworkPlan $networkPlan -ExistingState $existingState -GuestCredential $GuestCredential -Config $doctorConfig -SourceRoot $sourceRoot -ReportPath $doctorReportPath
        [void][IO.Directory]::CreateDirectory($DeploymentReportPath)
        $doctorJson = $doctorReport | ConvertTo-Json -Depth 12 -Compress
        [IO.File]::WriteAllText($doctorReportPath, $doctorJson, (New-Object System.Text.UTF8Encoding($true)))
        $doctorMaskedJson = [regex]::Replace($doctorJson, '\b100\.(?:\d{1,3}\.){2}\d{1,3}\b(?!/)', '100.x.x.x')
        $doctorMaskedJson
        exit 0
    }

    if ($ValidateOnly) {
        $createValidation = $null
        if ($Stage -eq 'Auto') {
            $createValidation = (& (Join-Path $PSScriptRoot 'scripts\Create-VM.ps1') -ConfigPath $ConfigPath -WindowsIsoPath $WindowsIsoPath -WindowsInstallMode $WindowsInstallMode -ValidateOnly -NoStart | ConvertFrom-Json)
        }
        [ordered]@{ Success = $true; Stage = $Stage; VmName = $VmName; InstallMode = $WindowsInstallMode; Network = $networkPlan; ReportDirectory = $DeploymentReportPath; RepositoryResolved = ($repositoryUrl -notmatch '^<'); CreateValidation = $createValidation } | ConvertTo-Json -Depth 6 -Compress
        exit 0
    }

    $gpuDetection = $null
    if ($Stage -in @('Auto', 'Configure')) {
        Assert-MuseAdministrator
        Assert-MuseHyperVReady
        if ($GpuPercent -gt 0) {
            $gpuDetection = (& (Join-Path $PSScriptRoot 'scripts\Install-GpuDriver.ps1') -DetectOnly -ConfigPath $ConfigPath | ConvertFrom-Json)
        }
    }
    if ($Stage -eq 'ResumeAfterTailscale') {
        Assert-MuseAdministrator
        Assert-MuseHyperVReady
        $resumeVm = Get-VM -Name $VmName -ErrorAction Stop
        if ($resumeVm.State -ne 'Running') { throw '虚拟机当前未运行，无法读取 Tailscale 登录状态。请先由你通过控制面板开机，再重新执行 ResumeAfterTailscale；本阶段不会替你开机。' }
        if (-not $existingState) { throw '没有找到本次部署的私人状态，不能复用旧地址或编造交接话术。请先完成 Auto 或 Configure。' }
    }
    if ($Stage -eq 'TailscaleLink') {
        Assert-MuseAdministrator
        Assert-MuseHyperVReady
        $linkVm = Get-VM -Name $VmName -ErrorAction Stop
        if ($linkVm.State -ne 'Running') { throw '虚拟机当前未运行，无法生成 Tailscale 登录链接。请先由你通过控制面板开机，再重新执行 TailscaleLink；本阶段不会替你开机。' }
        if (-not $existingState) { throw '没有找到本次部署的私人状态，不能编造登录链接。请先完成 Auto 或 Configure。' }
        $linkCredential = $GuestCredential
        if (-not $linkCredential) {
            if ($null -eq $existingState.GuestPassword) {
                throw '当前没有可用的 Windows 凭据（Manual 模式不会把密码保存到 deployment-state.json）。请通过 -GuestCredential 传入本次 muse 账户凭据，再执行 TailscaleLink；不要写入配置文件或仓库。'
            }
            $linkCredential = New-MuseInitialGuestCredential -Mode $GuestAccountMode -UserName $GuestUserName -Password ([string]$existingState.GuestPassword)
        }
        $linkSession = $null
        try {
            $linkSession = New-PSSession -VMName $VmName -Credential $linkCredential -ErrorAction Stop
            $linkResult = Get-MuseTailscaleLoginLink -Session $linkSession
        } finally {
            if ($linkSession) { Remove-PSSession $linkSession -ErrorAction SilentlyContinue }
        }
        [ordered]@{
            Success = $true
            Stage = 'TailscaleLink'
            BackendState = $linkResult.BackendState
            AuthURL = $linkResult.AuthURL
            LoginTriggered = $linkResult.Triggered
            Connected = $linkResult.Connected
            TailscaleIPv4 = $linkResult.TailscaleIPv4
            UserAction = '把 AuthURL 原样完整发到聊天页面，由使用者本人打开并登录同一个 Tailscale 私有网络；部署 AI 不代替登录、不索要账号密码或验证码。使用者回复登录完成后，执行 -Stage ResumeAfterTailscale 回读状态。'
            Message = if ($linkResult.Connected) { 'Tailscale 已经连接，无需再登录。' } elseif ($linkResult.AuthURL) { '已生成 Tailscale 官方登录授权链接；请发到聊天页面让使用者本人点击登录，链接有时效，过期后重新运行本阶段。' } else { '暂未获取到 Tailscale 授权链接；请检查客户机 Tailscale 服务与日志后重试。' }
        } | ConvertTo-Json -Depth 6 -Compress
        exit 0
    }

    $resourceSettingsPath = $null
    $createResult = $null
    if ($Stage -eq 'Auto') {
        $createArguments = @{ ConfigPath = $ConfigPath; WindowsIsoPath = $WindowsIsoPath; WindowsInstallMode = $WindowsInstallMode; NoStart = [bool]$NoStart }
        $createResult = (& (Join-Path $PSScriptRoot 'scripts\Create-VM.ps1') @createArguments | ConvertFrom-Json)
        if (-not $createResult.Success) { throw 'Create-VM 未成功。' }
        $resourceSettingsPath = Save-MuseControllerResourceSettings -RuntimePath $RuntimeDataPath
        if (-not (Test-Path -LiteralPath $resourceSettingsPath -PathType Leaf)) { throw '本次资源配置未同步到控制面板，已停止以免下次开机使用旧参数。' }
    }

    $controllerResult = $null
    if ($Stage -in @('Auto', 'Configure', 'Controller')) {
        $controllerResult = (& (Join-Path $PSScriptRoot 'scripts\Install-Controller.ps1') -ConfigPath $ConfigPath -SourceRoot $sourceRoot | ConvertFrom-Json)
        if (-not $controllerResult.Success -or -not (Test-Path -LiteralPath $controllerResult.Executable)) { throw '控制面板编译验收失败。' }
        if (-not $controllerResult.Shortcut -or -not (Test-Path -LiteralPath $controllerResult.Shortcut)) { throw '桌面“虚拟机”快捷方式验收失败。' }
    }

    if ($Stage -eq 'Controller') {
        [ordered]@{ Success = $true; Controller = $controllerResult } | ConvertTo-Json -Depth 6 -Compress
        exit 0
    }
    if ($Stage -eq 'Auto' -and $NoStart) {
        [ordered]@{ Success = $true; Created = $createResult; Controller = $controllerResult; ResourceSettingsPath = $resourceSettingsPath; Status = 'CreatedNotStarted'; Message = '未启动虚拟机；后续配置等待明确开机许可。' } | ConvertTo-Json -Depth 6 -Compress
        exit 0
    }

    if ($Stage -eq 'ResumeAfterTailscale') {
        if (-not $GuestCredential) {
            if ($null -eq $existingState.GuestPassword) { throw '当前没有可用的 Windows 凭据（Manual 模式不会把密码保存到 deployment-state.json）。请通过 -GuestCredential 传入本次 muse 账户凭据，再执行 ResumeAfterTailscale；不要复用其他虚拟机凭据。' }
            # Blank 模式密码为空字符串，不能用 ConvertTo-SecureString -String ''（Windows PowerShell 5.1 会拒绝）。
            $resumeMode = [string](Get-MusePropertyValue $existingState 'GuestAccountMode' ([string]$GuestAccountMode))
            $resumeUserName = [string](Get-MusePropertyValue $existingState 'GuestUserName' ([string]$GuestUserName))
            $GuestCredential = New-MuseInitialGuestCredential -Mode $resumeMode -UserName $resumeUserName -Password ([string]$existingState.GuestPassword)
        }
        $resumeSession = $null
        try {
            $resumeSession = New-PSSession -VMName $VmName -Credential $GuestCredential -ErrorAction Stop
            $resumeTailscale = Get-MuseTailscaleState -Session $resumeSession
        } finally {
            if ($resumeSession) { Remove-PSSession $resumeSession -ErrorAction SilentlyContinue }
        }
        if (-not $resumeTailscale.ServiceInstalled) { throw '虚拟机里尚未安装 Tailscale，不能生成已连接话术。请先完成 Auto 或 Configure。' }
        $state = @{}
        foreach ($property in $existingState.PSObject.Properties) { $state[$property.Name] = $property.Value }
        $state.TailscaleIPv4 = $resumeTailscale.TailscaleIPv4
        $state.TailscaleBackendState = $resumeTailscale.BackendState
        $state.TailscaleOnline = $resumeTailscale.Online
        $state.TailscaleConnected = $resumeTailscale.Connected
        $state.TailscaleServiceRunning = $resumeTailscale.ServiceRunning
        $state.TailscaleLastReadAt = (Get-Date).ToString('s')
        $state.UpdatedAt = (Get-Date).ToString('s')
        $null = Save-MusePrivateState -Directory $DeploymentReportPath -State $state
        $existingState = Get-MusePrivateState -Directory $DeploymentReportPath -VmName $VmName
    }

    if ($Stage -in @('Auto', 'Configure')) {
        if (-not $GuestCredential -and $existingState -and $null -ne $existingState.GuestPassword -and -not [string]::IsNullOrEmpty([string]$existingState.GuestPassword)) {
            $stateUserName = [string](Get-MusePropertyValue $existingState 'GuestUserName' ([string]$GuestUserName))
            $GuestCredential = New-Object PSCredential($stateUserName, (ConvertTo-SecureString ([string]$existingState.GuestPassword) -AsPlainText -Force))
        }
        if (-not $GuestCredential) {
            $GuestCredential = New-MuseInitialGuestCredential -Mode $GuestAccountMode -UserName $GuestUserName -Password $GuestPassword
        }
        $session = Wait-MuseGuestSession -VmName $VmName -Credential $GuestCredential -TimeoutMinutes $GuestInstallTimeoutMinutes
        try {
            $preservePassword = ($GuestAccountMode -eq 'Manual')
            $desiredPassword = $null
            if ($preservePassword) {
                # Manual 模式的 OOBE 密码由使用者自行保管；这里只校验凭据能连上，绝不重置密码，也不写入 state。
                $desiredPassword = $null
            } elseif ($GuestAccountMode -eq 'Blank' -and [string]::IsNullOrEmpty($GuestPassword) -and (-not $existingState -or [string]::IsNullOrEmpty([string]$existingState.GuestPassword))) {
                # Blank 模式默认保持空密码（使用者明确要求，不想记随机强密码）。
                # 需要强密码时改用 Manual，或在配置中显式填写 $GuestPassword。
                $desiredPassword = New-Object System.Security.SecureString
            } elseif ($existingState -and -not [string]::IsNullOrEmpty([string]$existingState.GuestPassword)) {
                $desiredPassword = ConvertTo-SecureString ([string]$existingState.GuestPassword) -AsPlainText -Force
            } elseif ($GuestPassword) {
                $desiredPassword = ConvertTo-SecureString $GuestPassword -AsPlainText -Force
            } else {
                $desiredPassword = ConvertTo-SecureString (New-MusePassword) -AsPlainText -Force
            }
            $guestNetwork = Set-MuseGuestNetworkAndIdentity -Session $session -Plan $networkPlan -UserName $GuestUserName -NewPassword $desiredPassword -EnableAutomaticLogon:$EnableAutoLogon -PreservePassword:$preservePassword
            $state = @{
                VmName = $VmName
                GuestUserName = $GuestUserName
                GuestAccountMode = $GuestAccountMode
                RepositoryUrl = $repositoryUrl
                GuestNatAddress = $networkPlan.GuestAddress
                TailscaleIPv4 = ''
                TailscaleBackendState = 'NotInstalled'
                TailscaleOnline = $false
                TailscaleConnected = $false
                GpuDriverStatus = if (-not $gpuDetection) { 'NotRequested' } elseif ($gpuDetection.HostDriverCopySupported) { 'PendingCopy' } else { 'Blocked' }
                GpuDriverBlockReason = if ($gpuDetection) { [string]$gpuDetection.Detection } else { '' }
                UpdatedAt = (Get-Date).ToString('s')
            }
            if (-not $preservePassword) {
                $state.GuestPassword = (Convert-MuseSecureString -Secure $desiredPassword)
                $state.PasswordMode = if ([string]::IsNullOrEmpty([string]$state.GuestPassword)) { 'Blank' } else { 'Explicit' }
            } else {
                $state.PasswordMode = 'Manual'
            }
            $null = Save-MusePrivateState -Directory $DeploymentReportPath -State $state

            $tailscaleResult = $null
            if (-not $SkipTailscale) {
                $tailscaleResult = Install-MuseTailscaleMsi -Session $session -SourceUrl $TailscaleMsiUrl -WorkingPath $VmStoragePath -ExpectedSha256 $TailscaleMsiSha256
                $tailscaleState = Get-MuseTailscaleState -Session $session
                $state.TailscaleIPv4 = $tailscaleState.TailscaleIPv4
                $state.TailscaleBackendState = $tailscaleState.BackendState
                $state.TailscaleOnline = $tailscaleState.Online
                $state.TailscaleConnected = $tailscaleState.Connected
                $state.TailscaleServiceRunning = $tailscaleState.ServiceRunning
                $state.TailscaleLastReadAt = (Get-Date).ToString('s')
                $state.TailscalePackageSha256 = $tailscaleResult.Sha256
                $state.TailscaleTransferVerified = $tailscaleResult.TransferVerified
                $state.UpdatedAt = (Get-Date).ToString('s')
                $null = Save-MusePrivateState -Directory $DeploymentReportPath -State $state
            }
            if ($gpuDetection) {
                if ($gpuDetection.HostDriverCopySupported) {
                    try {
                        $configuredCredential = if ($preservePassword) { $GuestCredential } else { New-Object PSCredential(".\$GuestUserName", $desiredPassword) }
                        $gpuInstall = (& (Join-Path $PSScriptRoot 'scripts\Install-GpuDriver.ps1') -ConfigPath $ConfigPath -Credential $configuredCredential -NoRestart | ConvertFrom-Json)
                        $state.GpuDriverStatus = $gpuInstall.Status
                        $state.GpuDriverHealthy = $gpuInstall.DriverHealthy
                        $state.GpuDriverTransferVerified = $gpuInstall.HashVerified
                        $state.GpuDriverBlockReason = $gpuInstall.Message
                        if ($gpuInstall.DriverVersion) { $state.HostDriverVersion = [string]$gpuInstall.DriverVersion }
                        if ($gpuInstall.FolderName) { $state.HostDriverFolder = [string]$gpuInstall.FolderName }
                    } catch {
                        $state.GpuDriverStatus = 'Blocked'
                        $state.GpuDriverHealthy = $false
                        $state.GpuDriverBlockReason = $_.Exception.Message
                    }
                } else {
                    $state.GpuDriverHealthy = $false
                }
                $state.UpdatedAt = (Get-Date).ToString('s')
                $null = Save-MusePrivateState -Directory $DeploymentReportPath -State $state
            }
        } finally {
            if ($session) { Remove-PSSession $session -ErrorAction SilentlyContinue }
        }
    }

    $finalState = Get-MusePrivateState -Directory $DeploymentReportPath -VmName $VmName
    if (-not $finalState) { throw '没有可用的私人部署状态；请先执行 Auto 或 Configure，不能编造连接话术。' }
    $report = New-MuseDeploymentReport -State $finalState -Directory $DeploymentReportPath -SourceRoot $sourceRoot
    $finalMode = [string](Get-MusePropertyValue $finalState 'GuestAccountMode' '')
    if (-not $finalMode) { $finalMode = [string](Get-MusePropertyValue $finalState 'PasswordMode' '') }
    $finalMessage = if ($report.Complete) {
        if ($finalMode -eq 'Manual') { '私人 Muse 连接话术已生成；Manual 密码由使用者自行保管，未保存到 state，均未写入公开仓库。' }
        else { '私人 Muse 连接话术已生成；密码在单独文件中，均未写入公开仓库。' }
    } else { '安装流程完成，但 Tailscale 登录或仓库地址仍待补充；未使用旧 IP 或虚构地址。' }
    [ordered]@{
        Success = $true
        Stage = $Stage
        VmName = $VmName
        ControllerCompiled = if ($controllerResult) { [bool]($controllerResult.Success -and (Test-Path -LiteralPath $controllerResult.Executable -PathType Leaf)) } else { $null }
        DesktopShortcutVerified = if ($controllerResult) { [bool]($controllerResult.Shortcut -and (Test-Path -LiteralPath $controllerResult.Shortcut -PathType Leaf)) } else { $null }
        ResourceSettingsSynchronized = [bool]$resourceSettingsPath
        NatAddress = $networkPlan.GuestAddress
        RdpTcpTest = if ($Stage -in @('Auto', 'Configure')) { Test-NetConnection -ComputerName $networkPlan.GuestAddress -Port 3389 -InformationLevel Quiet -WarningAction SilentlyContinue } else { $null }
        TailscaleState = if ($finalState.TailscaleConnected) { 'Connected' } else { $finalState.TailscaleBackendState }
        TailscaleConnected = [bool]$finalState.TailscaleConnected
        TailscaleOnline = [bool]$finalState.TailscaleOnline
        NeedsTailscaleLogin = -not [bool]$finalState.TailscaleConnected
        GpuDriverStatus = $finalState.GpuDriverStatus
        GpuDriverHealthy = $finalState.GpuDriverHealthy
        MusePromptReady = $report.Complete
        PrivateReportStatus = $report.Status
        PrivatePromptPath = $report.PromptPath
        PrivateCredentialPath = $report.CredentialPath
        Message = $finalMessage
    } | ConvertTo-Json -Depth 6 -Compress
} catch {
    Write-Error $_.Exception.Message -ErrorAction Stop
}
