[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$SourceRoot,
    [string]$DestinationPath,
    [string]$DesktopPath,
    [string]$ShortcutName = '虚拟机',
    [string]$ExecutableName = 'VmController',
    [switch]$NoShortcut
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

try {
    if (-not $SourceRoot) { $SourceRoot = Split-Path -Parent $PSScriptRoot }
    if ($ShortcutName -match '[\\/:*?"<>|]' -or [string]::IsNullOrWhiteSpace($ShortcutName)) { throw 'ShortcutName 包含无效文件名字符。' }
    if ($ExecutableName -notmatch '^[A-Za-z0-9._-]+$') { throw 'ExecutableName 只能包含字母、数字、点、下划线和连字符。' }
    if (-not $ConfigPath) {
        $local = Join-Path $SourceRoot 'config.local.ps1'
        $ConfigPath = if (Test-Path -LiteralPath $local) { $local } else { Join-Path $SourceRoot 'config.example.ps1' }
    }
    if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "配置文件不存在：$ConfigPath" }
    $invocationOverrides = @{}
    foreach ($key in $PSBoundParameters.Keys) { $invocationOverrides[$key] = $PSBoundParameters[$key] }
    . $ConfigPath
    foreach ($key in $invocationOverrides.Keys) { Set-Variable -Name $key -Value $invocationOverrides[$key] -Scope Local }
    if (-not $DestinationPath) { $DestinationPath = $ControllerInstallPath }
    if (-not $DesktopPath) { $DesktopPath = [Environment]::GetFolderPath('Desktop') }
    $sourceFile = Join-Path $SourceRoot 'src\VmController.cs'
    $resourceScript = Join-Path $SourceRoot 'scripts\Configure-Resources.ps1'
    $commonScript = Join-Path $SourceRoot 'scripts\Common.ps1'
    if (-not (Test-Path -LiteralPath $sourceFile)) { throw "找不到控制面板源码：$sourceFile" }
    if (-not (Test-Path -LiteralPath $resourceScript)) { throw "找不到资源脚本：$resourceScript" }
    if (-not (Test-Path -LiteralPath $commonScript)) { throw "找不到公共函数：$commonScript" }

    New-Item -ItemType Directory -Path $DestinationPath -Force | Out-Null
    $installedScripts = Join-Path $DestinationPath 'scripts'
    New-Item -ItemType Directory -Path $installedScripts -Force | Out-Null
    New-Item -ItemType Directory -Path $RuntimeDataPath -Force | Out-Null
    $installedResourceScript = Join-Path $installedScripts 'Configure-Resources.ps1'
    Copy-Item -LiteralPath $resourceScript -Destination $installedResourceScript -Force
    $installedCommonScript = Join-Path $installedScripts 'Common.ps1'
    Copy-Item -LiteralPath $commonScript -Destination $installedCommonScript -Force
    $runtimeConfig = Join-Path $RuntimeDataPath 'config.local.ps1'
    if ([IO.Path]::GetFullPath($ConfigPath) -ne [IO.Path]::GetFullPath($runtimeConfig)) {
        Copy-Item -LiteralPath $ConfigPath -Destination $runtimeConfig -Force
    }

    $manifest = Join-Path $DestinationPath 'VmController.manifest'
    @'
<?xml version="1.0" encoding="utf-8"?>
<assembly manifestVersion="1.0" xmlns="urn:schemas-microsoft-com:asm.v1">
  <assemblyIdentity version="1.0.0.0" name="MuseWindowsVM.Controller"/>
  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v2">
    <security><requestedPrivileges xmlns="urn:schemas-microsoft-com:asm.v3">
      <requestedExecutionLevel level="requireAdministrator" uiAccess="false" />
    </requestedPrivileges></security>
  </trustInfo>
  <compatibility xmlns="urn:schemas-microsoft-com:compatibility.v1">
    <application><supportedOS Id="{8e0f7a12-bfb3-4fe8-b9a5-48fd50a15a9a}" /></application>
  </compatibility>
</assembly>
'@ | Set-Content -LiteralPath $manifest -Encoding UTF8

    $controllerJson = Join-Path $RuntimeDataPath 'controller.json'
    [ordered]@{
        VmName = $VmName
        ConfigPath = $runtimeConfig
        ResourceScriptPath = $installedResourceScript
    } | ConvertTo-Json -Compress | Set-Content -LiteralPath $controllerJson -Encoding UTF8

    $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path -LiteralPath $compiler)) { throw '找不到 .NET Framework C# 编译器 csc.exe。' }
    $executable = Join-Path $DestinationPath ($ExecutableName + '.exe')
    $compilerOutput = & $compiler /nologo /target:winexe /platform:anycpu /optimize+ `
        /win32manifest:"$manifest" /out:"$executable" `
        /reference:System.dll /reference:System.Drawing.dll /reference:System.Windows.Forms.dll /reference:System.Web.Extensions.dll `
        "$sourceFile" 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $executable) -or (Get-Item -LiteralPath $executable).Length -le 0) {
        throw "控制面板编译失败：$compilerOutput"
    }

    $shortcutPath = $null
    if (-not $NoShortcut) {
        New-Item -ItemType Directory -Path $DesktopPath -Force | Out-Null
        $shortcutPath = Join-Path $DesktopPath ($ShortcutName + '.lnk')
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($shortcutPath)
        $shortcut.TargetPath = $executable
        $shortcut.Arguments = '--config "' + $controllerJson + '"'
        $shortcut.WorkingDirectory = $DestinationPath
        $shortcut.Description = "$VmName 虚拟机控制面板"
        $shortcut.Save()
        if (-not (Test-Path -LiteralPath $shortcutPath)) { throw "桌面快捷方式未生成：$shortcutPath" }
        $verifiedShortcut = $shell.CreateShortcut($shortcutPath)
        if ([IO.Path]::GetFullPath($verifiedShortcut.TargetPath) -ne [IO.Path]::GetFullPath($executable)) {
            throw '桌面快捷方式目标与刚编译的控制面板不一致。'
        }
    }
    [ordered]@{
        Success = $true
        Executable = $executable
        ControllerConfig = $controllerJson
        RuntimeConfig = $runtimeConfig
        Shortcut = $shortcutPath
        SilentPowerOperations = $true
        NormalShutdown = $true
    } | ConvertTo-Json -Compress
} catch {
    Write-Error $_.Exception.Message -ErrorAction Stop
}
