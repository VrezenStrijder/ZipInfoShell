<#
.SYNOPSIS
    ZipInfoShell 资源管理器右键菜单扩展：安装、卸载、打包与环境体检。

.DESCRIPTION
    -Action Register     注册扩展（自动请求管理员权限）
    -Action Unregister   注销扩展（自动请求管理员权限）
    -Action Stage        把 bin\<Configuration> 的产物收进 install 目录
    -Action Check        只做环境体检，不修改注册表

    注册时会写入 64 位与 32 位两个注册表视图，避免不同位数宿主进程读不到 CLSID。

.EXAMPLE
    install.ps1 -Action Check
    install.ps1 -Action Stage -Configuration Release
    install.ps1 -Action Register -RestartExplorer
#>
[CmdletBinding()]
param(
    [ValidateSet('Register', 'Unregister', 'Stage', 'Check')]
    [string]$Action = 'Register',

    [ValidateSet('Debug', 'Release')]
    [string]$Configuration = 'Release',

    # Machine 需要管理员权限，对所有用户生效；
    # User 只写当前用户注册表，无需管理员权限，适合受管控的机器。
    [ValidateSet('Machine', 'User')]
    [string]$Scope = 'Machine',

    # 注册完成后同时重启资源管理器（一般不需要）
    [switch]$RestartExplorer,

    # 由提权后的子进程使用：结束时等待回车，避免窗口一闪而过
    [switch]$PauseAtEnd
)

$ErrorActionPreference = 'Stop'

$script:InstallDir   = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:ProjectRoot  = Split-Path -Parent $script:InstallDir
$script:AssemblyName = 'ZipInfoShell.dll'
$script:RequiredFiles = @('ZipInfoShell.dll', 'SevenZipSharp.dll', '7z.dll')
$script:Clsid        = '{E07DD184-C1C7-4315-90C0-9A8A6582E671}'
$script:Extensions   = @('.zip', '.7z', '.rar', '.gz', '.tar')
$script:RegAsmVersion = 'v4.0.30319'
$script:MinNetRelease = 528040   # .NET Framework 4.8


# ------------------------------------------------------------------ 输出助手

function Write-Head([string]$Text) {
    Write-Host ''
    Write-Host "== $Text" -ForegroundColor Cyan
}

function Write-Ok([string]$Text)   { Write-Host "  [OK]   $Text" -ForegroundColor Green }
function Write-Warn([string]$Text) { Write-Host "  [警告] $Text" -ForegroundColor Yellow }
function Write-Err([string]$Text)  { Write-Host "  [错误] $Text" -ForegroundColor Red }
function Write-Info([string]$Text) { Write-Host "         $Text" -ForegroundColor DarkGray }


# ------------------------------------------------------------------ 基础探测

function Test-Administrator {
    $principal = New-Object Security.Principal.WindowsPrincipal(
        [Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-RegAsmCandidates {
    # 64 位系统上的 explorer.exe 是 64 位进程，只注册到 32 位视图会"注册成功但菜单不出现"。
    # 这里两个视图都返回，注册时各写一遍。
    $list = @()
    if ([Environment]::Is64BitOperatingSystem) {
        $path = Join-Path $env:WINDIR "Microsoft.NET\Framework64\$script:RegAsmVersion\RegAsm.exe"
        if (Test-Path -LiteralPath $path) { $list += [pscustomobject]@{ Path = $path; View = '64 位'; Bitness = 64 } }
    }
    $path32 = Join-Path $env:WINDIR "Microsoft.NET\Framework\$script:RegAsmVersion\RegAsm.exe"
    if (Test-Path -LiteralPath $path32) { $list += [pscustomobject]@{ Path = $path32; View = '32 位'; Bitness = 32 } }
    return $list
}

function Get-NetFrameworkRelease {
    $key = 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full'
    if (-not (Test-Path $key)) { return $null }
    $value = (Get-ItemProperty -Path $key -Name Release -ErrorAction SilentlyContinue).Release
    return $value
}

function Get-PEArchitecture([string]$Path) {
    try {
        $stream = [IO.File]::OpenRead($Path)
        try {
            $reader = New-Object IO.BinaryReader($stream)
            $stream.Position = 0x3C
            $peOffset = $reader.ReadInt32()
            $stream.Position = $peOffset + 4
            $machine = $reader.ReadUInt16()
        }
        finally { $stream.Dispose() }

        switch ($machine) {
            0x014c { return 'x86' }
            0x8664 { return 'x64' }
            0xAA64 { return 'ARM64' }
            default { return ('0x{0:X}' -f $machine) }
        }
    }
    catch { return '未知' }
}

function Get-AssemblyMode([string]$Path) {
    # 读 CLR 头标志，判断能否被 64 位资源管理器加载
    try {
        $bytes = [IO.File]::ReadAllBytes($Path)
        $peOffset = [BitConverter]::ToInt32($bytes, 0x3C)
        $optionalHeader = $peOffset + 24
        $magic = [BitConverter]::ToUInt16($bytes, $optionalHeader)
        $isPe32Plus = ($magic -eq 0x20B)

        $dataDirectories = $optionalHeader + $(if ($isPe32Plus) { 112 } else { 96 })
        $comDescriptorRva = [BitConverter]::ToInt32($bytes, $dataDirectories + 14 * 8)
        if ($comDescriptorRva -le 0) { return '非托管程序集' }

        $sectionTable = $optionalHeader + $(if ($isPe32Plus) { 240 } else { 224 })
        $sectionCount = [BitConverter]::ToUInt16($bytes, $peOffset + 6)
        $cliOffset = -1
        for ($i = 0; $i -lt $sectionCount; $i++) {
            $section = $sectionTable + $i * 40
            $virtualSize = [BitConverter]::ToInt32($bytes, $section + 8)
            $virtualAddress = [BitConverter]::ToInt32($bytes, $section + 12)
            $rawPointer = [BitConverter]::ToInt32($bytes, $section + 20)
            if ($comDescriptorRva -ge $virtualAddress -and $comDescriptorRva -lt ($virtualAddress + $virtualSize)) {
                $cliOffset = $rawPointer + ($comDescriptorRva - $virtualAddress)
                break
            }
        }
        if ($cliOffset -lt 0) { return '非托管程序集' }

        $flags = [BitConverter]::ToUInt32($bytes, $cliOffset + 16)
        if (($flags -band 0x2) -ne 0) { return 'x86（仅 32 位）' }
        if (($flags -band 0x20000) -ne 0) { return 'AnyCPU（优先 32 位）' }
        return 'AnyCPU'
    }
    catch { return '未知' }
}

function Resolve-ProgId([string]$Extension) {
    # 与 ShellExtLib.cs 保持一致：扩展名有默认 ProgID 时挂到 ProgID 下
    $key = "Registry::HKEY_CLASSES_ROOT\$Extension"
    if (Test-Path $key) {
        $default = (Get-ItemProperty -Path $key -ErrorAction SilentlyContinue).'(default)'
        if (-not [string]::IsNullOrEmpty($default)) { return $default }
    }
    return $Extension
}


# ------------------------------------------------------------------ 预检

function Test-Prerequisites {
    Write-Head 'install 目录文件'

    $missing = @()
    foreach ($file in $script:RequiredFiles) {
        $path = Join-Path $script:InstallDir $file
        if (Test-Path -LiteralPath $path) {
            Write-Ok $file
        }
        else {
            Write-Err "缺少 $file"
            $missing += $file
        }
    }

    if ($missing.Count -gt 0) {
        Write-Host ''
        Write-Err 'install 目录不完整，RegAsm 会报 RA0000（无法定位输入程序集或其依赖项）。'
        Write-Info "缺少：$($missing -join '、')"
        Write-Info '先运行 pack.cmd 重新收集产物，或把以下文件从 bin 目录拷到 install：'
        Write-Info '    ZipInfoShell.dll、SevenZipSharp.dll'
        Write-Info '7z.dll 是原生库，不参与编译，需单独保留在 install 目录。'
        return $false
    }

    $shellDll = Join-Path $script:InstallDir $script:AssemblyName

    Write-Head '程序集校验'
    try {
        $name = [Reflection.AssemblyName]::GetAssemblyName($shellDll)
        Write-Ok "托管程序集：$($name.Name) v$($name.Version)"
    }
    catch {
        Write-Err "$script:AssemblyName 不是可用的托管程序集，可能已损坏。"
        Write-Info $_.Exception.Message
        return $false
    }

    $dllMode = Get-AssemblyMode $shellDll
    $libArch = Get-PEArchitecture (Join-Path $script:InstallDir '7z.dll')
    Write-Info "程序集模式：$dllMode"
    Write-Info "7z.dll 架构：$libArch"

    if ([Environment]::Is64BitOperatingSystem) {
        if ($dllMode -like 'x86*') {
            Write-Warn '程序集仅支持 32 位，64 位资源管理器无法加载。'
            Write-Info '请在项目属性中把目标平台改为 AnyCPU，并取消“首选 32 位”。'
        }
        if ($libArch -ne 'x64') {
            Write-Warn "7z.dll 不是 x64（当前 $libArch），64 位资源管理器里解压会失败。"
            Write-Info '请使用 64 位 7z.dll；如需同时兼容 32 位，另放一份 7z_x86.dll。'
        }
    }
    elseif ($libArch -ne 'x86') {
        Write-Warn "32 位系统需要 x86 的 7z.dll（当前 $libArch）。"
    }

    return $true
}

function Test-Runtime {
    Write-Head '.NET Framework'

    $release = Get-NetFrameworkRelease
    if ($null -eq $release) {
        Write-Err '未检测到 .NET Framework 4.x。'
        Write-Info '请安装 .NET Framework 4.8 运行时后重试。'
        return $false
    }
    if ($release -lt $script:MinNetRelease) {
        Write-Warn "检测到 .NET Framework 版本偏低（Release=$release），项目目标为 4.8。"
        Write-Info '建议安装 .NET Framework 4.8，否则可能出现类型加载失败。'
    }
    else {
        Write-Ok ".NET Framework 4.8 或更高（Release=$release）"
    }

    $regAsmList = Get-RegAsmCandidates
    if ($regAsmList.Count -eq 0) {
        Write-Err '未找到 RegAsm.exe，.NET Framework 安装不完整。'
        return $false
    }
    foreach ($item in $regAsmList) {
        Write-Info "$($item.View)：$($item.Path)"
    }

    return $true
}


# ------------------------------------------------------------------ 注册 / 注销

function Invoke-RegAsm([string]$RegAsmPath, [switch]$Unregister) {
    $assemblyPath = Join-Path $script:InstallDir $script:AssemblyName
    $arguments = @($assemblyPath, '/nologo')
    if ($Unregister) { $arguments += '/unregister' } else { $arguments += '/Codebase' }

    # PowerShell 5.1 在 $ErrorActionPreference='Stop' 时会把原生程序的 stderr
    # 当作 NativeCommandError 抛出并中断脚本，因此这里改用文件重定向收集输出。
    $stdoutFile = [IO.Path]::GetTempFileName()
    $stderrFile = [IO.Path]::GetTempFileName()
    $process = $null

    Push-Location $script:InstallDir
    try {
        $startInfo = New-Object Diagnostics.ProcessStartInfo
        $startInfo.FileName = $RegAsmPath
        $startInfo.Arguments = ($arguments | ForEach-Object {
            if ($_ -match '\s') { '"{0}"' -f $_ } else { $_ }
        }) -join ' '
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.WorkingDirectory = $script:InstallDir
        $startInfo.StandardOutputEncoding = [Text.Encoding]::Default
        $startInfo.StandardErrorEncoding = [Text.Encoding]::Default

        $process = [Diagnostics.Process]::Start($startInfo)
        $stdout = $process.StandardOutput.ReadToEnd()
        $stderr = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
    }
    finally {
        Pop-Location
        if ($process) { $process.Dispose() }
    }

    $lines = (($stdout + "`n" + $stderr) -split "`r?`n") | Where-Object { $_.Trim() }
    $fatal = @()
    $warnings = @()

    foreach ($line in $lines) {
        $trimmed = $line.Trim()
        if ($trimmed -match 'warning\s+RA\d+') {
            $warnings += $trimmed
            continue
        }
        if ($trimmed -match 'error\s+RA\d+') {
            $fatal += $trimmed
            continue
        }
        Write-Info $trimmed
    }

    foreach ($warning in $warnings) {
        # 未签名程序集使用 /Codebase 时 RegAsm 必报这条警告，属预期行为
        if ($warning -match 'codebase') {
            Write-Info '（提示）程序集未签名，RegAsm 关于 /Codebase 的警告可以忽略。'
        }
        else {
            Write-Warn $warning
        }
    }

    foreach ($line in $fatal) { Write-Err $line }

    # 未签名 + /Codebase 会让 RegAsm 返回非零退出码，但注册往往已经完成，
    # 因此成败只看是否出现 error 行。
    return ($fatal.Count -eq 0)
}

function Get-RegistryRoots {
    # Machine 作用域在 64 位系统上要同时覆盖 64 位视图和 WOW6432Node，
    # 否则 32 位宿主进程读不到 CLSID。
    $roots = @()
    $roots += [pscustomobject]@{
        Name = '计算机（64 位视图）'
        Path = 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Classes'
        ClassesRoot = 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Classes'
    }
    if ([Environment]::Is64BitOperatingSystem) {
        $roots += [pscustomobject]@{
            Name = '计算机（32 位视图）'
            Path = 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Classes\WOW6432Node'
            ClassesRoot = 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Classes\WOW6432Node'
        }
    }
    $roots += [pscustomobject]@{
        Name = '当前用户'
        Path = 'Registry::HKEY_CURRENT_USER\Software\Classes'
        ClassesRoot = 'Registry::HKEY_CURRENT_USER\Software\Classes'
    }
    return $roots
}

function Show-RegistrationState {
    Write-Head '注册表状态'

    foreach ($root in (Get-RegistryRoots)) {
        $clsidKey = Join-Path $root.Path "CLSID\$script:Clsid"
        if (-not (Test-Path $clsidKey)) { continue }

        $inproc = Join-Path $clsidKey 'InprocServer32'
        $codeBase = $null
        if (Test-Path $inproc) {
            $codeBase = (Get-ItemProperty -Path $inproc -ErrorAction SilentlyContinue).CodeBase
        }
        Write-Ok "$($root.Name)：CLSID 已注册"
        if ($codeBase) {
            $localPath = $codeBase -replace '^file:/+', '' -replace '/', '\'
            Write-Info "CodeBase：$codeBase"
            if (-not (Test-Path -LiteralPath $localPath)) {
                Write-Warn 'CodeBase 指向的文件不存在，菜单会静默失效，请重新注册。'
            }
            elseif ($localPath -ne (Join-Path $script:InstallDir $script:AssemblyName)) {
                Write-Warn 'CodeBase 指向另一份副本，当前 install 目录的改动不会生效。'
            }
        }
        else {
            Write-Warn '缺少 CodeBase，程序集无法定位。'
        }
    }

    $registeredAnywhere = $false
    foreach ($root in (Get-RegistryRoots)) {
        $clsidKey = Join-Path $root.Path "CLSID\$script:Clsid"
        if (Test-Path $clsidKey) { $registeredAnywhere = $true }
    }
    if (-not $registeredAnywhere) {
        Write-Warn "CLSID $script:Clsid 未在任何作用域注册"
    }

    Write-Head '扩展名挂载'
    foreach ($extension in $script:Extensions) {
        $progId = Resolve-ProgId $extension
        $mounted = @()
        foreach ($root in (Get-RegistryRoots)) {
            foreach ($name in @($progId, $extension) | Select-Object -Unique) {
                $handlerKey = Join-Path $root.ClassesRoot "$name\shellex\ContextMenuHandlers\$script:Clsid"
                if (Test-Path $handlerKey) { $mounted += $root.Name; break }
            }
        }
        if ($mounted.Count -gt 0) {
            Write-Ok "$extension → $progId（$($mounted -join '、')）"
        }
        else {
            Write-Warn "$extension（$progId）未挂载"
        }
    }
}

function Restart-ExplorerIfRequested {
    if (-not $RestartExplorer) {
        Write-Info '提示：菜单一般即时生效；若未出现，注销后重新登录即可。'
        return
    }
    Write-Head '重启资源管理器'
    & taskkill.exe /F /IM explorer.exe 2>&1 | Out-Null
    Start-Sleep -Milliseconds 800
    Start-Process explorer.exe
    Write-Ok '已重启'
}

function Get-AssemblyIdentity {
    $path = Join-Path $script:InstallDir $script:AssemblyName
    $name = [Reflection.AssemblyName]::GetAssemblyName($path)
    $publicKeyToken = 'null'
    if ($name.GetPublicKeyToken()) {
        $publicKeyToken = ($name.GetPublicKeyToken() | ForEach-Object { $_.ToString('x2') }) -join ''
    }
    return [pscustomobject]@{
        FullName = '{0}, Version={1}, Culture=neutral, PublicKeyToken={2}' -f $name.Name, $name.Version, $publicKeyToken
        Version  = $name.Version.ToString()
        CodeBase = ('file:///{0}' -f $path.Replace('\', '/'))
    }
}

function Invoke-RegisterUserScope {
    # RegAsm 只能写 HKLM/HKCR，因此用户级注册直接按托管 COM 的注册格式写入 HKCU。
    # 这样在拿不到管理员权限的机器上也能用（例如公司受管控的设备）。
    Write-Head '写入当前用户注册表'

    $identity = Get-AssemblyIdentity
    $classesRoots = @('Registry::HKEY_CURRENT_USER\Software\Classes')
    if ([Environment]::Is64BitOperatingSystem) {
        $classesRoots += 'Registry::HKEY_CURRENT_USER\Software\Classes\WOW6432Node'
    }

    foreach ($root in $classesRoots) {
        $clsidKey = Join-Path $root "CLSID\$script:Clsid"
        $inprocKey = Join-Path $clsidKey 'InprocServer32'
        $versionKey = Join-Path $inprocKey $identity.Version
        $progIdKey = Join-Path $clsidKey 'ProgId'

        New-Item -Path $inprocKey -Force | Out-Null
        New-Item -Path $versionKey -Force | Out-Null

        Set-ItemProperty -Path $clsidKey -Name '(default)' -Value 'ZipInfoShell.FileContextMenuExt'
        Set-ItemProperty -Path $inprocKey -Name '(default)' -Value 'mscoree.dll'
        Set-ItemProperty -Path $inprocKey -Name 'ThreadingModel' -Value 'Both'
        Set-ItemProperty -Path $inprocKey -Name 'Class' -Value 'ZipInfoShell.FileContextMenuExt'
        Set-ItemProperty -Path $inprocKey -Name 'Assembly' -Value $identity.FullName
        Set-ItemProperty -Path $inprocKey -Name 'RuntimeVersion' -Value 'v4.0.30319'
        Set-ItemProperty -Path $inprocKey -Name 'CodeBase' -Value $identity.CodeBase

        Set-ItemProperty -Path $versionKey -Name 'Class' -Value 'ZipInfoShell.FileContextMenuExt'
        Set-ItemProperty -Path $versionKey -Name 'Assembly' -Value $identity.FullName
        Set-ItemProperty -Path $versionKey -Name 'RuntimeVersion' -Value 'v4.0.30319'
        Set-ItemProperty -Path $versionKey -Name 'CodeBase' -Value $identity.CodeBase

        New-Item -Path $progIdKey -Force | Out-Null
        Set-ItemProperty -Path $progIdKey -Name '(default)' -Value 'ZipInfoShell.FileContextMenuExt'

        $categoryKey = Join-Path $clsidKey 'Implemented Categories\{62C8FE65-4EBB-45E7-B440-6E39B2CDBF29}'
        New-Item -Path $categoryKey -Force | Out-Null

        foreach ($extension in $script:Extensions) {
            $progId = Resolve-ProgId $extension
            $handlerKey = Join-Path $root "$progId\shellex\ContextMenuHandlers\$script:Clsid"
            New-Item -Path $handlerKey -Force | Out-Null
            Set-ItemProperty -Path $handlerKey -Name '(default)' -Value 'ZipInfoShell.FileContextMenuExt Class'
        }

        Write-Ok "已写入 $root"
    }

    return $true
}

function Invoke-Register {
    Write-Host 'ZipInfoShell 注册' -ForegroundColor White

    if ($Scope -eq 'Machine' -and -not (Test-Administrator)) {
        Write-Err '机器级注册需要管理员权限。'
        Write-Info '若无法提权，可改用用户级注册：install.ps1 -Action Register -Scope User'
        return $false
    }
    if (-not (Test-Runtime)) { return $false }
    if (-not (Test-Prerequisites)) { return $false }

    if ($Scope -eq 'User') {
        if (-not (Invoke-RegisterUserScope)) { return $false }
        Show-RegistrationState
        Restart-ExplorerIfRequested
        Write-Host ''
        Write-Info '用户级注册只对当前用户生效，卸载时请同样使用 -Scope User。'
        return $true
    }

    $succeeded = $true
    foreach ($regAsm in (Get-RegAsmCandidates)) {
        Write-Head "写入注册表（$($regAsm.View) 视图）"
        if (Invoke-RegAsm -RegAsmPath $regAsm.Path) {
            Write-Ok 'RegAsm 执行完成'
        }
        else {
            Write-Err "$($regAsm.View) 视图注册失败，请看上方输出。"
            $succeeded = $false
        }
    }

    if (-not $succeeded) { return $false }

    Show-RegistrationState
    Restart-ExplorerIfRequested

    Write-Host ''
    Write-Info '注册记录的是 install 目录的绝对路径，移动或删除该目录后菜单会失效。'
    return $true
}

function Remove-RegistryArtifacts {
    Write-Head '清理注册表项'

    $roots = @(
        [pscustomobject]@{ Name = '计算机'; ClassesRoot = 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Classes' }
    )
    if ([Environment]::Is64BitOperatingSystem) {
        $roots += [pscustomobject]@{
            Name = '计算机（32 位视图）'
            ClassesRoot = 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Classes\WOW6432Node'
        }
    }
    $roots += [pscustomobject]@{ Name = '当前用户'; ClassesRoot = 'Registry::HKEY_CURRENT_USER\Software\Classes' }
    if ([Environment]::Is64BitOperatingSystem) {
        $roots += [pscustomobject]@{
            Name = '当前用户（32 位视图）'
            ClassesRoot = 'Registry::HKEY_CURRENT_USER\Software\Classes\WOW6432Node'
        }
    }

    foreach ($root in $roots) {
        $clsidKey = Join-Path $root.ClassesRoot "CLSID\$script:Clsid"
        if (Test-Path $clsidKey) {
            Remove-Item -Path $clsidKey -Recurse -Force
            Write-Ok "$($root.Name)：已删除 CLSID"
        }

        foreach ($extension in $script:Extensions) {
            $progId = Resolve-ProgId $extension
            # 扩展名本身和解析后的 ProgID 下都可能有残留
            foreach ($name in @($progId, $extension) | Select-Object -Unique) {
                $handlerKey = Join-Path $root.ClassesRoot "$name\shellex\ContextMenuHandlers\$script:Clsid"
                if (Test-Path $handlerKey) {
                    Remove-Item -Path $handlerKey -Recurse -Force
                    Write-Ok "$($root.Name)：已取消 $name 的挂载"
                }
            }
        }
    }
}

function Invoke-Unregister {
    Write-Host 'ZipInfoShell 注销' -ForegroundColor White

    if ($Scope -eq 'Machine' -and -not (Test-Administrator)) {
        Write-Err '机器级注销需要管理员权限。'
        Write-Info '若只做过用户级注册，请使用：install.ps1 -Action Unregister -Scope User'
        return $false
    }

    if ($Scope -eq 'User') {
        Remove-RegistryArtifacts
        Show-RegistrationState
        if ($RestartExplorer) { Restart-ExplorerIfRequested }
        return $true
    }

    $assemblyPath = Join-Path $script:InstallDir $script:AssemblyName
    if (-not (Test-Path -LiteralPath $assemblyPath)) {
        Write-Warn "install 目录缺少 $script:AssemblyName，改用注册表方式清理。"
        Remove-RegistryArtifacts
        Show-RegistrationState
        return $true
    }

    $succeeded = $true
    foreach ($regAsm in (Get-RegAsmCandidates)) {
        Write-Head "撤销注册（$($regAsm.View) 视图）"
        if (Invoke-RegAsm -RegAsmPath $regAsm.Path -Unregister) {
            Write-Ok '反注册完成'
        }
        else {
            Write-Warn "$($regAsm.View) 视图反注册未成功（可能本来就未注册）。"
        }
    }

    # RegAsm 只清 HKLM，用户级注册残留需单独清理
    Remove-RegistryArtifacts
    Show-RegistrationState
    if ($RestartExplorer) { Restart-ExplorerIfRequested }
    return $succeeded
}


# ------------------------------------------------------------------ 打包 / 体检

function Get-MSBuildPath {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path -LiteralPath $vswhere) {
        $found = & $vswhere -latest -products * -requires Microsoft.Component.MSBuild -find 'MSBuild\**\Bin\MSBuild.exe' 2>$null
        if ($found) { return ($found | Select-Object -First 1) }
    }
    $fallback = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\MSBuild.exe'
    if (Test-Path -LiteralPath $fallback) { return $fallback }
    return $null
}

function Invoke-Build([string]$ConfigurationName) {
    $msbuild = Get-MSBuildPath
    if (-not $msbuild) {
        Write-Err '未找到 MSBuild，无法自动构建。请先用 Visual Studio 生成项目。'
        return $false
    }

    $projectFile = Join-Path $script:ProjectRoot 'ZipInfoShell.csproj'
    Write-Head "构建 $ConfigurationName"
    Write-Info $msbuild
    & $msbuild $projectFile "/p:Configuration=$ConfigurationName" /v:minimal /nologo
    if ($LASTEXITCODE -ne 0) {
        Write-Err "构建失败（退出码 $LASTEXITCODE）。"
        return $false
    }
    Write-Ok '构建完成'
    return $true
}

function Test-FileLocked([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $stream = [IO.File]::Open($Path, 'Open', 'ReadWrite', 'None')
        $stream.Dispose()
        return $false
    }
    catch [IO.IOException] {
        return $true
    }
    catch {
        return $false
    }
}

function Copy-WithRetry([string]$Source, [string]$Destination, [int]$Attempts = 3) {
    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            Copy-Item -LiteralPath $Source -Destination $Destination -Force -ErrorAction Stop
            return $true
        }
        catch [IO.IOException] {
            if ($i -eq $Attempts) {
                Write-Err "无法写入 $(Split-Path $Destination -Leaf)：文件被占用。"
                Write-Info '该 DLL 正被资源管理器加载，先注销扩展或重启资源管理器后重试。'
                return $false
            }
            Start-Sleep -Milliseconds 400
        }
    }
    return $false
}

function Invoke-Stage {
    Write-Host '收集产物到 install 目录' -ForegroundColor White

    $binDir = Join-Path $script:ProjectRoot "bin\$Configuration"
    $binDll = Join-Path $binDir $script:AssemblyName

    if (-not (Test-Path -LiteralPath $binDll)) {
        if (-not (Invoke-Build $Configuration)) { return $false }
    }

    Write-Head "复制 $Configuration 产物"
    $copied = @()
    foreach ($file in @('ZipInfoShell.dll', 'ZipInfoShell.pdb', 'SevenZipSharp.dll', '7z.dll')) {
        $source = Join-Path $binDir $file
        if (-not (Test-Path -LiteralPath $source) -and $file -eq '7z.dll') {
            # 7z.dll 不参与编译，可能只存在于 install 目录
            $source = Join-Path $script:InstallDir '7z.dll'
        }
        if (-not (Test-Path -LiteralPath $source)) {
            Write-Warn "$file 未找到"
            continue
        }

        $destination = Join-Path $script:InstallDir $file
        $isSame = $false
        if (Test-Path -LiteralPath $destination) {
            $isSame = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash -eq
                      (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash
        }

        if ($isSame) {
            Write-Ok "$file（已是最新）"
            $copied += $file
            continue
        }

        if (Test-FileLocked $destination) {
            Write-Err "$file 被占用，无法覆盖为新版本。"
            Write-Info '通常是被资源管理器加载：先注销扩展（unreg.cmd）或重启资源管理器后重试。'
            continue
        }

        if (Copy-WithRetry -Source $source -Destination $destination) {
            Write-Ok "$file 已更新"
            $copied += $file
        }
    }

    Write-Host ''
    $missing = $script:RequiredFiles | Where-Object { $copied -notcontains $_ }
    if ($missing.Count -eq 0) {
        Write-Ok 'install 目录已就绪，可运行 reg.cmd 注册。'
        return $true
    }
    Write-Err "仍缺少或未更新：$($missing -join '、')"
    return $false
}

function Invoke-Check {
    Write-Host 'ZipInfoShell 环境体检' -ForegroundColor White

    Write-Head '系统'
    Write-Info "OS：$([Environment]::OSVersion.VersionString)"
    Write-Info "64 位系统：$([Environment]::Is64BitOperatingSystem)"
    Write-Info "当前进程：$(if ([Environment]::Is64BitProcess) { '64 位' } else { '32 位' })"
    Write-Info "管理员权限：$(Test-Administrator)"

    Write-Head 'install 目录'
    Write-Info $script:InstallDir

    $null = Test-Runtime
    $null = Test-Prerequisites
    Show-RegistrationState

    Write-Host ''
    Write-Info '本动作只做诊断，不修改注册表。'
}


# ------------------------------------------------------------------ 入口

function Start-Elevated {
    Write-Host '正在请求管理员权限，请在弹出的 UAC 窗口点“是”…' -ForegroundColor Yellow
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', ('"{0}"' -f $PSCommandPath),
        '-Action', $Action,
        '-Configuration', $Configuration,
        '-Scope', $Scope,
        '-PauseAtEnd'
    )
    if ($RestartExplorer) { $argList += '-RestartExplorer' }

    try {
        $process = Start-Process -FilePath (Get-Process -Id $PID).Path -Verb RunAs -ArgumentList $argList -Wait -PassThru
        return ($process.ExitCode -eq 0)
    }
    catch {
        Write-Err '提权被取消，未执行任何操作。'
        Write-Info '机器级注册必须提权；若无法提权，可改用用户级注册：'
        Write-Info '    install.ps1 -Action Register -Scope User'
        return $false
    }
}

$exitCode = 0
try {
    # 用户级注册不需要管理员权限，绝不能在这里触发 UAC
    $needAdmin = ($Scope -eq 'Machine' -and ($Action -eq 'Register' -or $Action -eq 'Unregister'))
    if ($needAdmin -and -not (Test-Administrator)) {
        if (-not (Start-Elevated)) { $exitCode = 1 }
    }
    else {
        $succeeded = switch ($Action) {
            'Register'   { Invoke-Register }
            'Unregister' { Invoke-Unregister }
            'Stage'      { Invoke-Stage }
            'Check'      { Invoke-Check; $true }
        }
        if (-not $succeeded) { $exitCode = 1 }
    }
}
catch {
    Write-Err $_.Exception.Message
    $exitCode = 1
}

Write-Host ''
if ($exitCode -eq 0) { Write-Host '完成。' -ForegroundColor Green }
else { Write-Host '未完成，请看上方错误信息。' -ForegroundColor Red }

if ($PauseAtEnd) { Read-Host '按回车关闭窗口' | Out-Null }

exit $exitCode
