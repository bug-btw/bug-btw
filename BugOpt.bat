@echo off
setlocal DisableDelayedExpansion
chcp 65001 >nul 2>&1
title BugOPT
set "PSX=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "PSX=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
set "BUG_SELF=%~f0"
set "BUG_ARGS=%*"
fltmc >nul 2>&1
if errorlevel 1 goto :Elevate
"%PSX%" -NoProfile -ExecutionPolicy Bypass -Command "$d=Join-Path $env:ProgramData 'BugOPT'; $null=New-Item -ItemType Directory -Path $d -Force; $s=[IO.File]::ReadAllText($env:BUG_SELF); $m='#'+'PSBEGIN'; $i=$s.IndexOf($m); if($i -lt 0){exit 3}; $f=Join-Path $d 'engine.ps1'; [IO.File]::WriteAllText($f,$s.Substring($i+$m.Length),(New-Object Text.UTF8Encoding $true)); & $f; exit $LASTEXITCODE"
set "BUG_RC=%errorlevel%"
if /i not "%~1"=="/silent" pause
exit /b %BUG_RC%
:Elevate
"%PSX%" -NoProfile -ExecutionPolicy Bypass -Command "try{ $a=$env:BUG_ARGS; if($a){Start-Process -FilePath $env:BUG_SELF -ArgumentList $a -Verb RunAs}else{Start-Process -FilePath $env:BUG_SELF -Verb RunAs} }catch{ Write-Host 'Permissao de administrador negada. O BugOPT precisa de elevacao.' }"
exit /b
#PSBEGIN
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$ConfirmPreference = 'None'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

$ArgList = @("$env:BUG_ARGS" -split '\s+' | Where-Object { $_ })
$Dry = $ArgList -contains '/check'
$Dir = Join-Path $env:ProgramData 'BugOPT'
$LogFile = Join-Path $Dir 'bugopt.log'
$StateFile = Join-Path $Dir 'state.json'
$null = New-Item -ItemType Directory -Path $Dir -Force
try { if ((Get-Item -LiteralPath $LogFile -ErrorAction Stop).Length -gt 524288) { Move-Item -LiteralPath $LogFile -Destination ($LogFile + '.old') -Force } } catch {}

$script:N = 0
$script:Fails = 0
$script:Skipped = 0
$script:Reboot = $false
$script:NetOk = $null
$script:NetChecked = $false

function Say([string]$K, [string]$T, [string]$M) {
    $c = switch ($K) { 'ok' { 'Green' } 'chg' { 'Cyan' } 'skip' { 'DarkGray' } 'warn' { 'Yellow' } 'err' { 'Red' } 'head' { 'Magenta' } default { 'Gray' } }
    Write-Host ('[{0}] {1}' -f $T, $M) -ForegroundColor $c
    try { Add-Content -LiteralPath $LogFile -Value ('{0} {1,-4} [{2}] {3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $K.ToUpper(), $T, $M) -Encoding UTF8 } catch {}
}

function Rep([string]$T, [int]$n, [string]$did, [string]$had) {
    if ($n -gt 0) {
        if ($Dry) { Say 'chg' $T ("$n pendente(s): $did") } else { Say 'ok' $T ("$n ajuste(s): $did") }
    } else {
        Say 'skip' $T $had
    }
}

function Step([string]$Tag, [scriptblock]$Body) {
    try { $null = & $Body } catch {
        $script:Fails++
        Say 'err' $Tag ('Falha isolada, demais etapas continuam: ' + $_.Exception.Message)
    }
}

function Run([string]$Exe, [string[]]$Arguments) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $o = @()
    try { $o = @(& $Exe @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $old }
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = $o }
}

function LoadState {
    $h = @{}
    try {
        $o = Get-Content -LiteralPath $StateFile -Raw -ErrorAction Stop | ConvertFrom-Json
        foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = [string]$p.Value }
    } catch {}
    $h
}
$State = LoadState

function Mark([string]$k, [string]$v = '') {
    if ($Dry) { return }
    if (-not $v) { $v = (Get-Date).ToString('o') }
    $State[$k] = $v
    try { ($State | ConvertTo-Json) | Set-Content -LiteralPath $StateFile -Encoding UTF8 } catch {}
}

function Due([string]$k, [double]$days) {
    if (-not $State.ContainsKey($k)) { return $true }
    try {
        $t = [datetime]::Parse($State[$k], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        return (((Get-Date) - $t).TotalDays -ge $days)
    } catch { return $true }
}

function U32($x) { [BitConverter]::ToUInt32([BitConverter]::GetBytes([int64]$x), 0) }

function RegRoot([string]$h) {
    $hv = switch ($h) { 'HKLM' { 'LocalMachine' } 'HKCU' { 'CurrentUser' } 'HKCR' { 'ClassesRoot' } }
    [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]$hv, [Microsoft.Win32.RegistryView]::Registry64)
}

function RegOpen([string]$p, [int]$mode) {
    $i = $p.IndexOf('\')
    $root = RegRoot ($p.Substring(0, $i))
    $sub = $p.Substring($i + 1)
    if ($mode -eq 0) { return $root.OpenSubKey($sub) }
    if ($mode -eq 1) { return $root.CreateSubKey($sub) }
    return $root.OpenSubKey($sub, $true)
}

function RegGet([string]$p, [string]$n) {
    $k = $null
    try {
        $k = RegOpen $p 0
        if ($k) { return $k.GetValue($n, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) }
    } catch {} finally { if ($k) { $k.Close() } }
    return $null
}

function RegNames([string]$p) {
    $k = $null
    try {
        $k = RegOpen $p 0
        if ($k) { return @($k.GetValueNames()) }
    } catch {} finally { if ($k) { $k.Close() } }
    return @()
}

function RegSet([string]$p, [string]$n, $v, [string]$t = 'DWord') {
    $cur = $null
    $kind = ''
    $k = $null
    try {
        $k = RegOpen $p 0
        if ($k) {
            try {
                $kind = [string]$k.GetValueKind($n)
                $cur = $k.GetValue($n, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            } catch {}
        }
    } catch {} finally { if ($k) { $k.Close() } }
    $same = $false
    if ($kind -eq $t) {
        switch ($t) {
            'DWord' { $same = ((U32 $cur) -eq (U32 $v)) }
            'Binary' { $same = ((@($cur) -join ',') -eq (@($v) -join ',')) }
            default { $same = ([string]$cur -eq [string]$v) }
        }
    }
    if ($same) { return }
    $script:N++
    if ($Dry) { return }
    $w = $null
    try {
        $w = RegOpen $p 1
        $val = $v
        if ($t -eq 'DWord') { $val = [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32](U32 $v)), 0) }
        $w.SetValue($n, $val, [Microsoft.Win32.RegistryValueKind]$t)
    } catch {
        $script:Fails++
        Say 'err' 'REGISTRO' ("Nao foi possivel gravar $p\$n")
    } finally { if ($w) { $w.Close() } }
}

function RegDel([string]$p, [string]$n) {
    if (-not ((RegNames $p) -contains $n)) { return }
    $script:N++
    if ($Dry) { return }
    $w = $null
    try {
        $w = RegOpen $p 2
        $w.DeleteValue($n, $false)
    } catch {
        $script:Fails++
        Say 'err' 'REGISTRO' ("Nao foi possivel remover $p\$n")
    } finally { if ($w) { $w.Close() } }
}

function RegDelKey([string]$p) {
    $i = $p.IndexOf('\')
    $root = RegRoot ($p.Substring(0, $i))
    $sub = $p.Substring($i + 1)
    $k = $null
    try { $k = $root.OpenSubKey($sub) } catch {}
    if (-not $k) { return }
    $k.Close()
    $script:N++
    if ($Dry) { return }
    try { $root.DeleteSubKeyTree($sub, $false) } catch { $script:Fails++ }
}

function Svc([string]$n, [string]$mode) {
    $want = @{ off = 4; demand = 3; auto = 2 }[$mode]
    $word = @{ off = 'disabled'; demand = 'demand'; auto = 'auto' }[$mode]
    $cur = RegGet "HKLM\SYSTEM\CurrentControlSet\Services\$n" 'Start'
    if ($null -eq $cur) { return }
    if ([int]$cur -eq $want) { return }
    $script:N++
    $script:Reboot = $true
    if ($Dry) { return }
    $r = Run 'sc.exe' @('config', $n, 'start=', $word)
    if ($r.Code -ne 0) {
        $script:Skipped++
        return
    }
    if ($mode -eq 'off') {
        $s = Get-Service -Name $n -ErrorAction SilentlyContinue
        if ($s -and $s.Status -eq 'Running') { try { Stop-Service -Name $n -Force -ErrorAction Stop } catch {} }
    }
}

function Task([string]$full, [string]$want) {
    $i = $full.LastIndexOf('\')
    $tp = $full.Substring(0, $i + 1)
    $tn = $full.Substring($i + 1)
    $t = Get-ScheduledTask -TaskPath $tp -TaskName $tn -ErrorAction SilentlyContinue
    if (-not $t) { return }
    $dis = ($t.State -eq 'Disabled')
    if ($want -eq 'off' -and $dis) { return }
    if ($want -eq 'on' -and -not $dis) { return }
    $script:N++
    if ($Dry) { return }
    try {
        if ($want -eq 'off') { $null = Disable-ScheduledTask -TaskPath $tp -TaskName $tn -ErrorAction Stop }
        else { $null = Enable-ScheduledTask -TaskPath $tp -TaskName $tn -ErrorAction Stop }
    } catch { $script:Skipped++ }
}

function NeedNet {
    if ($script:NetOk) { return $true }
    $tries = 6
    if ($script:NetChecked) { $tries = 1 }
    $script:NetChecked = $true
    for ($i = 0; $i -lt $tries; $i++) {
        foreach ($h in '1.1.1.1', '8.8.8.8') {
            $c = $null
            try {
                $c = New-Object Net.Sockets.TcpClient
                $a = $c.BeginConnect($h, 443, $null, $null)
                if ($a.AsyncWaitHandle.WaitOne(2500) -and $c.Connected) {
                    $script:NetOk = $true
                    return $true
                }
            } catch {} finally { if ($c) { $c.Close() } }
        }
        Start-Sleep -Seconds 2
    }
    return $false
}

function GetFile([string]$Url, [string]$Out, [long]$Min) {
    for ($i = 1; $i -le 3; $i++) {
        try {
            Remove-Item -LiteralPath $Out -Force -ErrorAction SilentlyContinue
            Invoke-WebRequest -Uri $Url -OutFile $Out -UseBasicParsing -TimeoutSec 300
            if ((Test-Path -LiteralPath $Out) -and ((Get-Item -LiteralPath $Out).Length -ge $Min)) { return $true }
        } catch {}
        Start-Sleep -Seconds (2 * $i)
    }
    return $false
}

function SigOk([string]$f, [string]$who) {
    try {
        $s = Get-AuthenticodeSignature -LiteralPath $f
        return (($s.Status -eq 'Valid') -and ($s.SignerCertificate.Subject -match $who))
    } catch { return $false }
}

function CleanDir([string]$p, [double]$days) {
    if (-not (Test-Path -LiteralPath $p)) { return 0 }
    $cut = (Get-Date).AddDays(-$days)
    $n = 0
    foreach ($i in @(Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue)) {
        if ($i.LastWriteTime -ge $cut) { continue }
        if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        try {
            Remove-Item -LiteralPath $i.FullName -Recurse -Force -ErrorAction Stop
            $n++
        } catch {}
    }
    return $n
}

function RebootPending {
    return ((Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'))
}

function FindChrome {
    $c = @("$env:ProgramFiles\Google\Chrome\Application\chrome.exe", "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe", "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe")
    return ($c | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1)
}

function OtherBrowser {
    $c = @(
        "$env:ProgramFiles\Mozilla Firefox\firefox.exe", "${env:ProgramFiles(x86)}\Mozilla Firefox\firefox.exe",
        "$env:ProgramFiles\BraveSoftware\Brave-Browser\Application\brave.exe", "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\Application\brave.exe",
        "$env:LOCALAPPDATA\Programs\Opera\opera.exe", "$env:LOCALAPPDATA\Vivaldi\Application\vivaldi.exe", "$env:ProgramFiles\Vivaldi\Application\vivaldi.exe",
        "$env:LOCALAPPDATA\Programs\Opera GX\opera.exe", "$env:ProgramFiles\LibreWolf\librewolf.exe"
    )
    return ($c | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1)
}

function EdgeSetups {
    $roots = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application", "$env:ProgramFiles\Microsoft\Edge\Application")
    $r = @()
    foreach ($d in $roots) {
        if (-not (Test-Path -LiteralPath $d)) { continue }
        foreach ($v in @(Get-ChildItem -LiteralPath $d -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d' })) {
            $s = Join-Path $v.FullName 'Installer\setup.exe'
            if (Test-Path -LiteralPath $s) { $r += $s }
        }
    }
    return $r
}

function PcfgList {
    $r = Run 'powercfg.exe' @('/list')
    foreach ($l in $r.Out) {
        if ($l -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\s*\((.*?)\)') {
            [pscustomobject]@{ Guid = $Matches[1]; Name = $Matches[2] }
        }
    }
}

function PcfgActive {
    $r = Run 'powercfg.exe' @('/getactivescheme')
    foreach ($l in $r.Out) {
        if ($l -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') { return $Matches[1] }
    }
    return $null
}

function PcfgGet([string]$g, [string]$sub, [string]$set) {
    $r = Run 'powercfg.exe' @('/query', $g, $sub, $set)
    if ($r.Code -ne 0) { return $null }
    $v = @()
    foreach ($l in $r.Out) {
        if ($l -match ':\s*0x([0-9a-fA-F]{1,8})\s*$') { $v += [Convert]::ToInt64($Matches[1], 16) }
    }
    if ($v.Count -lt 2) { return $null }
    return @($v[$v.Count - 2], $v[$v.Count - 1])
}

function PcfgSet([string]$g, [string]$sub, [string]$set, [int]$val, [string]$scope) {
    $cur = PcfgGet $g $sub $set
    if ($null -eq $cur) { return $false }
    $changed = $false
    $targets = @()
    if ($scope -eq 'both') { $targets = @(@('ac', 0), @('dc', 1)) } else { $targets = @(, @('ac', 0)) }
    foreach ($t in $targets) {
        if ([int64]$cur[$t[1]] -eq [int64]$val) { continue }
        $script:N++
        $changed = $true
        if ($Dry) { continue }
        $r = Run 'powercfg.exe' @(('/set' + $t[0] + 'valueindex'), $g, $sub, $set, [string]$val)
        if ($r.Code -ne 0) { $script:Skipped++ }
    }
    return $changed
}

$Mutex = $null
try {
    $created = $false
    $Mutex = New-Object Threading.Mutex($true, 'Global\BugOPT_Engine', [ref]$created)
    if (-not $created) {
        Say 'warn' 'BUGOPT' 'Outra instancia do BugOPT ja esta em execucao.'
        exit 4
    }
} catch {}

Write-Host ''
Write-Host '============================================================' -ForegroundColor Magenta
Write-Host ' BugOPT - Otimizacao Inteligente para Windows 10 e 11' -ForegroundColor Magenta
Write-Host '============================================================' -ForegroundColor Magenta
if ($Dry) { Say 'warn' 'MODO' 'Verificacao somente leitura (/check): nada sera alterado.' }

if ($PSVersionTable.PSVersion.Major -lt 5) {
    Say 'err' 'SISTEMA' 'PowerShell 5.0 ou superior e necessario. Nada foi alterado.'
    exit 2
}
$OS = Get-CimInstance Win32_OperatingSystem
$Build = [int]$OS.BuildNumber
if (([version]$OS.Version).Major -lt 10 -or $Build -lt 10240) {
    Say 'err' 'SISTEMA' ('Windows 10 ou 11 e necessario (versao ' + $OS.Version + ' detectada). Nada foi alterado.')
    exit 2
}
if ($env:SAFEBOOT_OPTION) {
    Say 'err' 'SISTEMA' 'Modo de Seguranca detectado. Execute em modo normal. Nada foi alterado.'
    exit 2
}
if (-not [Environment]::Is64BitProcess -and [Environment]::Is64BitOperatingSystem) {
    Say 'err' 'SISTEMA' 'PowerShell de 32 bits detectado em Windows de 64 bits. Execute pelo prompt normal. Nada foi alterado.'
    exit 2
}

$IsWin11 = ($Build -ge 22000)
$WinName = 'Windows 10'
if ($IsWin11) { $WinName = 'Windows 11' }
$Edition = [string](RegGet 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion' 'EditionID')
$HasStore = -not ($Edition -match '^(IoT)?Enterprise[SG]')
$CS = Get-CimInstance Win32_ComputerSystem
$RamGB = [int][math]::Round($CS.TotalPhysicalMemory / 1GB)
$Laptop = (@(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue).Count -gt 0)
$kind = 'desktop'
if ($Laptop) { $kind = 'notebook' }
Say 'info' 'SISTEMA' ("$WinName build $Build ($Edition), $RamGB GB de RAM, perfil $kind.")

Step 'RESTAURACAO' {
    if (-not (Due 'restorepoint' 7)) { Say 'skip' 'RESTAURACAO' 'Ponto de restauracao recente ja existe.'; return }
    if ($Dry) { $script:N++; Say 'chg' 'RESTAURACAO' 'Pendente: criar ponto de restauracao.'; return }
    try {
        Checkpoint-Computer -Description 'BugOPT' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop
        Mark 'restorepoint'
        Say 'ok' 'RESTAURACAO' 'Ponto de restauracao criado antes das alteracoes.'
    } catch {
        Say 'warn' 'RESTAURACAO' 'Ponto de restauracao indisponivel (Protecao do Sistema desativada). Seguindo sem ele.'
    }
}

Step 'SERVICOS' {
    $n0 = $script:N
    $s0 = $script:Skipped
    foreach ($s in 'DiagTrack', 'dmwappushservice', 'diagnosticshub.standardcollector.service', 'WerSvc', 'wercplsupport', 'PcaSvc', 'TrkWks', 'SysMain', 'MapsBroker', 'NetTcpPortSharing', 'RemoteRegistry', 'wisvc', 'WMPNetworkSvc', 'RetailDemo', 'OneSyncSvc', 'MessagingService') { Svc $s 'off' }
    foreach ($s in 'WpnService', 'WpnUserService', 'CDPUserSvc', 'cbdhsvc', 'DPS') { Svc $s 'auto' }
    foreach ($s in 'ClipSVC', 'AppXSvc', 'StateRepository', 'InstallService', 'LicenseManager', 'wlidsvc', 'TokenBroker', 'camsvc', 'PushToInstall', 'icssvc', 'lfsvc', 'XblAuthManager', 'XblGameSave', 'XboxNetApiSvc', 'XboxGipSvc', 'WdiServiceHost', 'WdiSystemHost', 'BITS', 'wuauserv') { Svc $s 'demand' }
    if (-not $Dry) {
        foreach ($s in 'WpnService', 'ClipSVC', 'StateRepository') {
            $sv = Get-Service -Name $s -ErrorAction SilentlyContinue
            if ($sv -and $sv.Status -ne 'Running' -and $sv.StartType -ne 'Disabled') { try { Start-Service -Name $s -ErrorAction Stop } catch {} }
        }
    }
    Rep 'SERVICOS' ($script:N - $n0) 'telemetria desabilitada e servicos do Shell/Store restaurados.' 'servicos ja estavam no estado correto.'
    if (($script:Skipped - $s0) -gt 0) { Say 'skip' 'SERVICOS' (($script:Skipped - $s0).ToString() + ' servico(s) protegido(s) pelo sistema foram preservados.') }
}

Step 'TAREFAS' {
    $n0 = $script:N
    $s0 = $script:Skipped
    foreach ($t in '\Microsoft\Windows\Application Experience\Microsoft Compatibility Appraiser', '\Microsoft\Windows\Application Experience\ProgramDataUpdater', '\Microsoft\Windows\Application Experience\StartupAppTask', '\Microsoft\Windows\Application Experience\PcaPatchDbTask', '\Microsoft\Windows\Autochk\Proxy', '\Microsoft\Windows\Customer Experience Improvement Program\Consolidator', '\Microsoft\Windows\Customer Experience Improvement Program\KernelCeipTask', '\Microsoft\Windows\Customer Experience Improvement Program\UsbCeip', '\Microsoft\Windows\DiskDiagnostic\Microsoft-Windows-DiskDiagnosticDataCollector', '\Microsoft\Windows\Feedback\Siuf\DmClient', '\Microsoft\Windows\Feedback\Siuf\DmClientOnScenarioDownload', '\Microsoft\Windows\PI\Sqm-Tasks', '\Microsoft\Windows\NetTrace\GatherNetworkInfo', '\Microsoft\Windows\Windows Error Reporting\QueueReporting', '\Microsoft\Windows\Device Information\Device', '\Microsoft\Windows\Device Information\Device User', '\Microsoft\Windows\Maps\MapsToastTask', '\Microsoft\Windows\Maps\MapsUpdateTask', '\Microsoft\Windows\Speech\SpeechModelDownloadTask', '\Microsoft\Windows\Power Efficiency Diagnostics\AnalyzeSystem', '\Microsoft\Windows\Maintenance\WinSAT', '\Microsoft\Windows\RetailDemo\CleanupOfflineContent', '\Microsoft\Windows\Wdi\ResolutionHost') { Task $t 'off' }
    foreach ($t in '\Microsoft\Windows\License Manager\TempSignedLicenseExchange', '\Microsoft\Windows\Clip\License Validation', '\Microsoft\Windows\WindowsUpdate\Automatic App Update', '\Microsoft\Windows\Defrag\ScheduledDefrag', '\Microsoft\Windows\CloudExperienceHost\CreateObjectTask', '\Microsoft\Windows\Setup\SetupCleanupTask') { Task $t 'on' }
    Rep 'TAREFAS' ($script:N - $n0) 'tarefas de telemetria desabilitadas e de licenca/Store restauradas.' 'tarefas agendadas ja estavam no estado correto.'
    if (($script:Skipped - $s0) -gt 0) { Say 'skip' 'TAREFAS' (($script:Skipped - $s0).ToString() + ' tarefa(s) protegida(s) pelo sistema foram preservadas.') }
}

Step 'TELEMETRIA' {
    $n0 = $script:N
    $dc = 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\DataCollection'
    RegSet $dc 'AllowTelemetry' 0
    RegSet $dc 'MaxTelemetryAllowed' 0
    $dp = 'HKLM\SOFTWARE\Policies\Microsoft\Windows\DataCollection'
    RegSet $dp 'AllowTelemetry' 0
    RegSet $dp 'LimitDiagnosticLogCollection' 1
    RegSet $dp 'DisableOneSettingsDownloads' 1
    RegSet $dp 'DoNotShowFeedbackNotifications' 1
    $ac = 'HKLM\SOFTWARE\Policies\Microsoft\Windows\AppCompat'
    RegSet $ac 'DisableInventory' 1
    RegSet $ac 'DisablePCA' 1
    RegSet $ac 'DisableUAR' 1
    RegSet $ac 'AITEnable' 0
    RegSet 'HKLM\SOFTWARE\Policies\Microsoft\SQMClient\Windows' 'CEIPEnable' 0
    RegSet 'HKLM\SOFTWARE\Policies\Microsoft\Windows\TabletPC' 'PreventHandwritingDataSharing' 1
    RegSet 'HKLM\SOFTWARE\Policies\Microsoft\Windows\HandwritingErrorReports' 'PreventHandwritingErrorReports' 1
    $ls = 'HKLM\SOFTWARE\Policies\Microsoft\Windows\LocationAndSensors'
    RegSet $ls 'DisableLocation' 1
    RegSet $ls 'DisableLocationScripting' 1
    RegSet $ls 'DisableWindowsLocationProvider' 1
    RegSet 'HKLM\SOFTWARE\Policies\Microsoft\Windows\AdvertisingInfo' 'DisabledByGroupPolicy' 1
    RegSet 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 0
    $cc = 'HKLM\SOFTWARE\Policies\Microsoft\Windows\CloudContent'
    RegSet $cc 'DisableWindowsConsumerFeatures' 1
    RegSet $cc 'DisableSoftLanding' 1
    RegSet $cc 'DisableCloudOptimizedContent' 1
    RegSet $cc 'DisableConsumerAccountStateContent' 1
    $ws = 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Windows Search'
    RegSet $ws 'AllowSearchToUseLocation' 0
    RegSet $ws 'DisableWebSearch' 1
    RegSet $ws 'ConnectedSearchUseWeb' 0
    RegSet 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Explorer' 'DisableSearchBoxSuggestions' 1
    RegSet 'HKCU\SOFTWARE\Policies\Microsoft\Windows\Explorer' 'DisableSearchBoxSuggestions' 1
    if ($IsWin11) { RegSet 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsAI' 'DisableAIDataAnalysis' 1 }
    $ip = 'HKLM\SOFTWARE\Policies\Microsoft\InputPersonalization'
    RegSet $ip 'AllowInputPersonalization' 0
    RegSet $ip 'RestrictImplicitInkCollection' 1
    RegSet $ip 'RestrictImplicitTextCollection' 1
    $sy = 'HKLM\SOFTWARE\Policies\Microsoft\Windows\System'
    RegSet $sy 'PublishUserActivities' 0
    RegSet $sy 'UploadUserActivities' 0
    RegSet $sy 'EnableActivityFeed' 0
    RegSet 'HKLM\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization' 'DODownloadMode' 0
    RegSet 'HKLM\SOFTWARE\Policies\Microsoft\MRT' 'DontReportInfectionInformation' 1
    RegSet 'HKLM\SYSTEM\CurrentControlSet\Control\WMI\Autologger\AutoLogger-Diagtrack-Listener' 'Start' 0
    RegSet 'HKLM\SYSTEM\CurrentControlSet\Control\WMI\Autologger\SQMLogger' 'Start' 0
    RegSet 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 0
    RegSet 'HKCU\SOFTWARE\Microsoft\InputPersonalization' 'RestrictImplicitInkCollection' 1
    RegSet 'HKCU\SOFTWARE\Microsoft\InputPersonalization' 'RestrictImplicitTextCollection' 1
    RegSet 'HKCU\SOFTWARE\Microsoft\Personalization\Settings' 'AcceptedPrivacyPolicy' 0
    RegSet 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Privacy' 'TailoredExperiencesWithDiagnosticDataEnabled' 0
    RegSet 'HKCU\SOFTWARE\Microsoft\Speech_OneCore\Settings\OnlineSpeechPrivacy' 'HasAccepted' 0
    RegSet 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Diagnostics\DiagTrack' 'ShowedToastAtLevel' 1
    RegSet 'HKCU\SOFTWARE\Microsoft\Siuf\Rules' 'NumberOfSIUFInPeriod' 0
    RegSet 'HKCU\SOFTWARE\Microsoft\Siuf\Rules' 'PeriodInNanoSeconds' 0
    $ea = 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    RegSet $ea 'Start_TrackProgs' 0
    RegSet $ea 'Start_TrackEnabled' 0
    $cd = 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
    foreach ($v in 'ContentDeliveryAllowed', 'OemPreInstalledAppsEnabled', 'PreInstalledAppsEnabled', 'PreInstalledAppsEverEnabled', 'SilentInstalledAppsEnabled', 'SoftLandingEnabled', 'SubscribedContentEnabled', 'SubscribedContent-310093Enabled', 'SubscribedContent-314559Enabled', 'SubscribedContent-338387Enabled', 'SubscribedContent-338388Enabled', 'SubscribedContent-338389Enabled', 'SubscribedContent-338393Enabled', 'SubscribedContent-353694Enabled', 'SubscribedContent-353696Enabled', 'SystemPaneSuggestionsEnabled') { RegSet $cd $v 0 }
    RegDel 'HKLM\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy' 'LetAppsRunInBackground'
    RegDel 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' 'GlobalUserDisabled'
    RegDel 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\CurrentVersion\Software Protection Platform' 'NoGenTicket'
    RegDel 'HKLM\SYSTEM\CurrentControlSet\Control' 'SvcHostSplitThresholdInKB'
    RegDel 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\Maintenance' 'MaintenanceDisabled'
    RegDel 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' 'StartupDelayInMSec'
    RegDel 'HKCU\Control Panel\Desktop' 'LowLevelHooksTimeout'
    RegDel 'HKLM\SOFTWARE\Policies\Microsoft\EdgeUpdate' 'InstallDefault'
    Rep 'TELEMETRIA' ($script:N - $n0) 'politicas de privacidade e telemetria aplicadas.' 'politicas de privacidade ja estavam aplicadas.'
}

Step 'HOSTS' {
    $hosts = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
    $list = 'vortex.data.microsoft.com', 'vortex-win.data.microsoft.com', 'telecommand.telemetry.microsoft.com', 'telecommand.telemetry.microsoft.com.nsatc.net', 'oca.telemetry.microsoft.com', 'oca.telemetry.microsoft.com.nsatc.net', 'sqm.telemetry.microsoft.com', 'sqm.telemetry.microsoft.com.nsatc.net', 'watson.telemetry.microsoft.com', 'watson.telemetry.microsoft.com.nsatc.net', 'watson.microsoft.com', 'settings-sandbox.data.microsoft.com', 'diagnostics.support.microsoft.com', 'corp.sts.microsoft.com', 'statsfe1.ws.microsoft.com', 'pre.footprintpredict.com', 'i1.services.social.microsoft.com', 'i1.services.social.microsoft.com.nsatc.net', 'feedback.windows.com', 'feedback.microsoft-hohm.com', 'feedback.search.microsoft.com'
    $lines = @()
    if (Test-Path -LiteralPath $hosts) { $lines = @([IO.File]::ReadAllLines($hosts)) }
    $have = @{}
    foreach ($l in $lines) {
        $t = ($l -replace '#.*$', '').Trim()
        if (-not $t) { continue }
        $p = @($t -split '\s+')
        if ($p.Count -ge 2 -and $p[0] -eq '0.0.0.0') { for ($i = 1; $i -lt $p.Count; $i++) { $have[$p[$i].ToLower()] = $true } }
    }
    $add = @($list | Where-Object { -not $have.ContainsKey($_) })
    $bad = @($lines | Where-Object { $_ -match 'update\.microsoft\.com\.akadns\.net' })
    $n = $add.Count + $bad.Count
    if ($n -eq 0) { Say 'skip' 'HOSTS' 'bloqueio de hosts de telemetria ja estava aplicado.'; return }
    $script:N += $n
    if ($Dry) { Say 'chg' 'HOSTS' "$n pendente(s): hosts de telemetria."; return }
    $bak = Join-Path $Dir 'hosts.bak'
    if ((Test-Path -LiteralPath $hosts) -and -not (Test-Path -LiteralPath $bak)) { Copy-Item -LiteralPath $hosts -Destination $bak -Force }
    try {
        $enc = New-Object Text.UTF8Encoding $false
        if ($bad.Count -gt 0) {
            $new = @($lines | Where-Object { $_ -notmatch 'update\.microsoft\.com\.akadns\.net' })
            $new += @($add | ForEach-Object { "0.0.0.0 $_" })
            [IO.File]::WriteAllLines($hosts, $new, $enc)
        } else {
            $txt = [IO.File]::ReadAllText($hosts)
            $pre = ''
            if ($txt.Length -gt 0 -and -not $txt.EndsWith("`n")) { $pre = "`r`n" }
            [IO.File]::AppendAllText($hosts, ($pre + ((@($add | ForEach-Object { "0.0.0.0 $_" })) -join "`r`n") + "`r`n"), $enc)
        }
        $null = Run 'ipconfig.exe' @('/flushdns')
        Say 'ok' 'HOSTS' "$n ajuste(s): hosts de telemetria bloqueados (backup em $bak)."
    } catch {
        $script:Skipped++
        Say 'warn' 'HOSTS' 'Arquivo hosts protegido (antivirus ou atributo somente leitura). Preservado sem alteracoes.'
    }
}

Step 'ACL' {
    $al = Join-Path $env:ProgramData 'Microsoft\Diagnosis\ETLLogs\AutoLogger'
    if (-not (Test-Path -LiteralPath $al)) { return }
    $r = Run 'icacls.exe' @($al)
    if (($r.Out -join ' ') -match 'SYSTEM:\(DENY\)') {
        $script:N++
        if ($Dry) { Say 'chg' 'ACL' 'Pendente: remover bloqueio de SYSTEM no AutoLogger.'; return }
        $null = Run 'icacls.exe' @($al, '/remove:d', 'SYSTEM')
        Say 'ok' 'ACL' 'Bloqueio antigo de SYSTEM removido do AutoLogger.'
    }
}

Step 'REGISTRO' {
    $n0 = $script:N
    $sp = 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
    $gm = "$sp\Tasks\Games"
    RegSet 'HKLM\SYSTEM\CurrentControlSet\Control' 'WaitToKillServiceTimeout' '5000' 'String'
    RegSet 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Serialize' 'StartupDelayInMSec' 0
    $dk = 'HKCU\Control Panel\Desktop'
    RegSet $dk 'AutoEndTasks' '1' 'String'
    RegSet $dk 'HungAppTimeout' '3000' 'String'
    RegSet $dk 'WaitToKillAppTimeout' '5000' 'String'
    RegSet $dk 'MenuShowDelay' '0' 'String'
    RegSet $sp 'SystemResponsiveness' 10
    RegSet $sp 'NetworkThrottlingIndex' 4294967295
    RegSet $gm 'GPU Priority' 8
    RegSet $gm 'Priority' 6
    RegSet $gm 'Scheduling Category' 'High' 'String'
    RegSet $gm 'SFIO Priority' 'High' 'String'
    RegSet $gm 'Affinity' 0
    RegSet $gm 'Background Only' 'False' 'String'
    RegSet $gm 'Clock Rate' 10000
    $pl = 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
    RegSet $pl 'EnableLUA' 1
    RegSet $pl 'DisableAutomaticRestartSignOn' 1
    $mm = 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'
    RegSet $mm 'ClearPageFileAtShutdown' 0
    RegSet $mm 'LargeSystemCache' 0
    if ($RamGB -ge 16) {
        RegSet $mm 'DisablePagingExecutive' 1
    } elseif ((RegGet $mm 'DisablePagingExecutive') -eq 1) {
        RegSet $mm 'DisablePagingExecutive' 0
    }
    RegSet 'HKLM\SYSTEM\CurrentControlSet\Control\PriorityControl' 'Win32PrioritySeparation' 38
    $ms = 'HKCU\Control Panel\Mouse'
    RegSet $ms 'MouseSpeed' '0' 'String'
    RegSet $ms 'MouseThreshold1' '0' 'String'
    RegSet $ms 'MouseThreshold2' '0' 'String'
    RegSet $ms 'MouseHoverTime' '400' 'String'
    RegSet $ms 'DoubleClickSpeed' '500' 'String'
    RegSet $ms 'MouseSensitivity' '10' 'String'
    RegSet 'HKCU\Control Panel\Keyboard' 'KeyboardDelay' '0' 'String'
    RegSet 'HKCU\Control Panel\Keyboard' 'KeyboardSpeed' '31' 'String'
    RegSet 'HKLM\SYSTEM\CurrentControlSet\Services\mouclass\Parameters' 'MouseDataQueueSize' 100
    RegSet 'HKLM\SYSTEM\CurrentControlSet\Services\kbdclass\Parameters' 'KeyboardDataQueueSize' 100
    RegSet 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Psched' 'NonBestEffortLimit' 0
    Rep 'REGISTRO' ($script:N - $n0) 'responsividade, memoria, input, prioridade e QoS ajustados.' 'ajustes de responsividade, memoria, input e QoS ja estavam aplicados.'
}

Step 'STARTUP' {
    $n0 = $script:N
    $pat = '^(OneDrive|MicrosoftEdgeAutoLaunch|Teams|MicrosoftTeams|com\.squirrel)'
    foreach ($p in 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Run', 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run', 'HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run') {
        foreach ($n in (RegNames $p)) { if ($n -match $pat) { RegDel $p $n } }
    }
    Rep 'STARTUP' ($script:N - $n0) 'entradas de inicializacao indesejadas removidas.' 'nenhuma entrada de inicializacao indesejada.'
}

Step 'DNS' {
    $want = @('94.140.14.14', '94.140.15.15', '2a10:50c0::ad1:ff', '2a10:50c0::ad2:ff')
    $norm = { param($a) (@($a | ForEach-Object { try { ([ipaddress]$_).ToString() } catch { "$_" } }) | Sort-Object) -join ',' }
    $wantN = & $norm $want
    $ad = @(Get-NetAdapter -Physical -ErrorAction Stop)
    if ($ad.Count -eq 0) { Say 'skip' 'DNS' 'Nenhum adaptador fisico encontrado.'; return }
    $n0 = $script:N
    $fail = 0
    foreach ($a in $ad) {
        $cur = @(Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue | ForEach-Object { $_.ServerAddresses })
        if ((& $norm $cur) -eq $wantN) { continue }
        $script:N++
        if ($Dry) { continue }
        try { Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses $want -ErrorAction Stop } catch { $fail++ }
    }
    $tpl = 'https://dns.adguard-dns.com/dns-query'
    try {
        if (-not (Get-Command Get-DnsClientDohServerAddress -ErrorAction SilentlyContinue)) { throw 'sem DoH' }
        $doh = @(Get-DnsClientDohServerAddress -ErrorAction Stop)
        foreach ($s in $want) {
            $e = $doh | Where-Object { try { ([ipaddress]$_.ServerAddress).ToString() -eq ([ipaddress]$s).ToString() } catch { $false } } | Select-Object -First 1
            if ($e -and $e.DohTemplate -eq $tpl) { continue }
            $script:N++
            if ($Dry) { continue }
            try {
                if ($e) { Remove-DnsClientDohServerAddress -ServerAddress $s -ErrorAction Stop }
                Add-DnsClientDohServerAddress -ServerAddress $s -DohTemplate $tpl -AllowFallbackToUdp $true -AutoUpgrade $true -ErrorAction Stop
            } catch { $fail++ }
        }
    } catch {
        Say 'skip' 'DNS' 'DNS sobre HTTPS indisponivel nesta build do Windows (requer Windows 10 21H2 ou superior).'
    }
    if ($fail -gt 0) { Say 'warn' 'DNS' "$fail operacao(oes) de DNS nao puderam ser aplicadas." }
    if ($script:N -gt $n0 -and -not $Dry) { $null = Run 'ipconfig.exe' @('/flushdns') }
    Rep 'DNS' ($script:N - $n0) 'DNS AdGuard (IPv4 + IPv6) com criptografia DoH aplicado nos adaptadores fisicos.' 'DNS AdGuard e DoH ja estavam configurados.'
}

Step 'MEM' {
    if ($RamGB -lt 16) { Say 'skip' 'MEM' "Compressao de memoria mantida (somente $RamGB GB de RAM)."; return }
    if (-not (Get-Command Get-MMAgent -ErrorAction SilentlyContinue)) { Say 'skip' 'MEM' 'Memory Compression nao gerenciavel nesta build do Windows.'; return }
    $mm = Get-MMAgent
    if ($null -eq $mm.MemoryCompression) { Say 'skip' 'MEM' 'Memory Compression nao gerenciavel nesta build do Windows.'; return }
    if (-not $mm.MemoryCompression) { Say 'skip' 'MEM' 'Memory Compression ja estava desabilitada.'; return }
    $script:N++
    if ($Dry) { Say 'chg' 'MEM' 'Pendente: desabilitar Memory Compression.'; return }
    Disable-MMAgent -MemoryCompression -ErrorAction Stop
    $script:Reboot = $true
    Say 'ok' 'MEM' 'Memory Compression desabilitada (efetiva apos reiniciar).'
}

Step 'POWER' {
    $plan = @(PcfgList | Where-Object { $_.Name -eq 'BugOPT' } | Select-Object -First 1)
    $g = $null
    $changed = $false
    if ($plan.Count -gt 0) {
        $g = $plan[0].Guid
    } else {
        $script:N++
        if ($Dry) { Say 'chg' 'POWER' 'Pendente: criar o plano de energia BugOPT.'; return }
        $bases = @('e9a42b02-d5df-448d-aa00-03f14749eb61', '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c')
        if ($Laptop) { $bases = @('381b4222-f694-41f0-9685-ff5bb260df2e', '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c') }
        foreach ($b in $bases) {
            $r = Run 'powercfg.exe' @('/duplicatescheme', $b)
            if ($r.Code -eq 0 -and (($r.Out -join ' ') -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})')) { $g = $Matches[1]; break }
        }
        if (-not $g) { Say 'warn' 'POWER' 'Nenhum plano base disponivel. Plano de energia atual preservado.'; return }
        $null = Run 'powercfg.exe' @('/changename', $g, 'BugOPT', 'Performance maxima - BugOPT')
        Say 'ok' 'POWER' 'Plano de energia BugOPT criado.'
        $changed = $true
    }
    $scope = 'both'
    if ($Laptop) { $scope = 'ac' }
    $tun = @(
        @('SUB_PROCESSOR', 'PROCTHROTTLEMIN', 100, $scope), @('SUB_PROCESSOR', 'PROCTHROTTLEMAX', 100, $scope), @('SUB_PROCESSOR', 'PERFBOOSTMODE', 2, $scope), @('SUB_PROCESSOR', 'PERFBOOSTPOL', 100, $scope),
        @('SUB_SLEEP', 'STANDBYIDLE', 0, $scope), @('SUB_SLEEP', 'HIBERNATEIDLE', 0, $scope), @('SUB_VIDEO', 'VIDEOIDLE', 0, $scope), @('SUB_DISK', 'DISKIDLE', 0, $scope), @('SUB_PCIEXPRESS', 'ASPM', 0, $scope),
        @('SUB_PROCESSOR', 'PERFINCPOL', 2, 'ac'), @('SUB_PROCESSOR', 'PERFDECPOL', 1, 'ac'), @('SUB_PROCESSOR', 'PERFINCTHRESHOLD', 10, 'ac'), @('SUB_PROCESSOR', 'PERFDECTHRESHOLD', 8, 'ac'),
        @('SUB_PROCESSOR', 'CPHEADROOM', 0, 'ac'), @('SUB_PROCESSOR', 'LATENCYHINTPERF', 100, 'ac'), @('SUB_SLEEP', 'HYBRIDSLEEP', 0, 'ac'), @('SUB_SLEEP', 'RTCWAKE', 0, 'ac'),
        @('SUB_VIDEO', 'ADAPTBRIGHT', 0, 'ac'), @('SUB_NONE', 'CONNECTIVITYINSTANDBY', 0, 'ac')
    )
    foreach ($t in $tun) { if (PcfgSet $g $t[0] $t[1] ([int]$t[2]) $t[3]) { $changed = $true } }
    $act = PcfgActive
    $needAct = ($act -ne $g)
    if ($needAct) { $script:N++ }
    if ($Dry) {
        if ($changed -or $needAct) { Say 'chg' 'POWER' 'Pendente: ajustar/ativar o plano BugOPT.' } else { Say 'skip' 'POWER' 'Plano BugOPT ja esta correto e ativo.' }
        return
    }
    if ($changed -or $needAct) {
        $null = Run 'powercfg.exe' @('/setactive', $g)
        $suffix = ''
        if ($Laptop) { $suffix = ' (bateria preservada: ajustes de performance apenas na tomada)' }
        Say 'ok' 'POWER' ('Plano BugOPT configurado e ativo' + $suffix + '.')
    } else {
        Say 'skip' 'POWER' 'Plano BugOPT ja esta correto e ativo.'
    }
}

Step 'PAGE' {
    $boot = $env:SystemDrive.TrimEnd(':').ToUpper()
    $ssd = @()
    foreach ($d in @(Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object { $_.MediaType -eq 'SSD' -or $_.BusType -eq 'NVMe' })) {
        foreach ($p in @(Get-Partition -DiskNumber $d.DeviceId -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter })) {
            $l = ([string]$p.DriveLetter).ToUpper()
            if ($ssd -notcontains $l) { $ssd += $l }
        }
    }
    $order = @()
    if ($ssd -contains $boot) { $order += $boot }
    $order += @($ssd | Where-Object { $_ -ne $boot } | Sort-Object)
    if ($order.Count -gt 3) { $order = @($order[0..2]) }
    if ($order.Count -eq 0) { Say 'skip' 'PAGE' 'Nenhum SSD elegivel. Paginacao automatica mantida.'; return }
    $plan = [ordered]@{}
    foreach ($l in $order) {
        $size = 25600
        if ($l -eq $boot) { $size = 2048 }
        if ($order.Count -eq 1) { $size = 16384 }
        $vol = Get-Volume -DriveLetter $l -ErrorAction SilentlyContinue
        $cur = 0
        $pf = Get-Item -LiteralPath ($l + ':\pagefile.sys') -Force -ErrorAction SilentlyContinue
        if ($pf) { $cur = $pf.Length / 1MB }
        if ($vol -and ((($vol.SizeRemaining / 1MB) + $cur) -lt ($size + 8192))) {
            Say 'warn' 'PAGE' "Espaco insuficiente em ${l}: para $size MB. Unidade ignorada."
            continue
        }
        $plan[$l] = $size
    }
    if ($plan.Count -eq 0) { Say 'skip' 'PAGE' 'Sem espaco seguro nos SSDs. Paginacao automatica mantida.'; return }
    $cs = Get-CimInstance Win32_ComputerSystem
    $set = @(Get-CimInstance Win32_PageFileSetting -ErrorAction SilentlyContinue)
    $ok = (-not $cs.AutomaticManagedPagefile)
    foreach ($l in $plan.Keys) {
        $e = $set | Where-Object { $_.Name -ieq ($l + ':\pagefile.sys') } | Select-Object -First 1
        if (-not $e -or $e.InitialSize -ne $plan[$l] -or $e.MaximumSize -ne $plan[$l]) { $ok = $false }
    }
    if ($ok) { Say 'skip' 'PAGE' 'Paginacao ja estava corretamente configurada.'; return }
    $script:N++
    if ($Dry) { Say 'chg' 'PAGE' 'Pendente: configurar paginacao fixa nos SSDs.'; return }
    if ($cs.AutomaticManagedPagefile) { Set-CimInstance -InputObject $cs -Property @{ AutomaticManagedPagefile = $false } -Confirm:$false }
    foreach ($l in @($plan.Keys)) {
        $path = $l + ':\pagefile.sys'
        $sz = [int]$plan[$l]
        $e = $set | Where-Object { $_.Name -ieq $path } | Select-Object -First 1
        if ($e) { Set-CimInstance -InputObject $e -Property @{ InitialSize = $sz; MaximumSize = $sz } -Confirm:$false }
        else { $null = New-CimInstance -ClassName Win32_PageFileSetting -Property @{ Name = $path; InitialSize = $sz; MaximumSize = $sz } }
    }
    $script:Reboot = $true
    Say 'ok' 'PAGE' 'Paginacao gerenciada manualmente e otimizada nos SSDs (efetiva apos reiniciar).'
}

Step 'VISUAL' {
    $n0 = $script:N
    $vf = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects'
    $ea = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    $dk = 'HKCU\Control Panel\Desktop'
    RegSet $vf 'VisualFXSetting' 3
    RegSet $dk 'UserPreferencesMask' ([byte[]](0x90, 0x12, 0x03, 0x80, 0x10, 0x00, 0x00, 0x00)) 'Binary'
    RegSet $dk 'FontSmoothing' '2' 'String'
    RegSet $dk 'FontSmoothingType' 2
    RegSet $dk 'FontSmoothingGamma' 1450
    RegSet $dk 'DragFullWindows' '0' 'String'
    RegSet "$dk\WindowMetrics" 'MinAnimate' '0' 'String'
    RegSet $ea 'IconsOnly' 0
    RegSet $ea 'TaskbarAnimations' 0
    RegSet $ea 'EnableAeroPeek' 0
    RegSet $ea 'ListviewShadow' 0
    RegSet $ea 'ListviewAlphaSelect' 0
    RegSet $ea 'ExtendedUIHoverTime' 0
    if (($script:N - $n0) -gt 0) { $script:Reboot = $true }
    Rep 'VISUAL' ($script:N - $n0) 'efeitos visuais ajustados para performance (miniaturas e ClearType mantidos).' 'efeitos visuais ja estavam configurados para performance.'
}

Step 'LIMPEZA' {
    if ($Dry) {
        $pend = 0
        foreach ($p in @($env:TEMP, (Join-Path $env:SystemRoot 'Temp'))) {
            if (Test-Path -LiteralPath $p) { $pend += @(Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) }).Count }
        }
        if ($pend -gt 0) { $script:N++; Say 'chg' 'LIMPEZA' "$pend item(ns) antigos pendentes em Temp." } else { Say 'skip' 'LIMPEZA' 'Nada antigo para limpar em Temp.' }
        return
    }
    $lines = @()
    $u = CleanDir $env:TEMP 1
    if ($u -gt 0) { $lines += "$u em Temp do usuario" }
    $w = CleanDir (Join-Path $env:SystemRoot 'Temp') 1
    if ($w -gt 0) { $lines += "$w em Temp do Windows" }
    $pf = 0
    $pfd = Join-Path $env:SystemRoot 'Prefetch'
    if (Test-Path -LiteralPath $pfd) {
        $cut = (Get-Date).AddDays(-14)
        foreach ($f in @(Get-ChildItem -LiteralPath $pfd -Filter '*.pf' -Force -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cut })) {
            try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $pf++ } catch {}
        }
    }
    if ($pf -gt 0) { $lines += "$pf em Prefetch" }
    $c = (CleanDir (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\INetCache') 3) + (CleanDir (Join-Path $env:APPDATA 'Microsoft\Windows\Recent') 7)
    if ($c -gt 0) { $lines += "$c em caches (INetCache, Recentes)" }
    $tot = $u + $w + $pf + $c
    if ($tot -gt 0) { $script:N++; Say 'ok' 'LIMPEZA' ('Removidos: ' + ($lines -join '; ') + '.') }
    else { Say 'skip' 'LIMPEZA' 'Temp, Prefetch e caches ja estavam limpos.' }
}

Step 'LIXEIRA' {
    $cnt = 0
    try { $cnt = [int](New-Object -ComObject Shell.Application).NameSpace(10).Items().Count } catch {}
    if ($cnt -le 0) { Say 'skip' 'LIXEIRA' 'Lixeira ja estava vazia.'; return }
    $script:N++
    if ($Dry) { Say 'chg' 'LIXEIRA' "Pendente: esvaziar $cnt item(ns)."; return }
    Clear-RecycleBin -Force -ErrorAction SilentlyContinue
    Say 'ok' 'LIXEIRA' "$cnt item(ns) removido(s) da Lixeira."
}

Step 'WU' {
    $dl = Join-Path $env:SystemRoot 'SoftwareDistribution\Download'
    if (-not (Test-Path -LiteralPath $dl)) { Say 'skip' 'WU' 'Cache do Windows Update inexistente.'; return }
    if (RebootPending) { Say 'skip' 'WU' 'Reinicio pendente: cache do Windows Update preservado.'; return }
    $cut = (Get-Date).AddDays(-7)
    $old = @(Get-ChildItem -LiteralPath $dl -Force -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cut })
    if ($old.Count -eq 0) { Say 'skip' 'WU' 'Cache do Windows Update ja estava limpo.'; return }
    $script:N++
    if ($Dry) { Say 'chg' 'WU' ($old.Count.ToString() + ' item(ns) antigos pendentes no cache do Windows Update.'); return }
    $was = @{}
    foreach ($s in 'wuauserv', 'bits') {
        $sv = Get-Service -Name $s -ErrorAction SilentlyContinue
        $was[$s] = ($sv -and $sv.Status -eq 'Running')
        if ($was[$s]) { try { Stop-Service -Name $s -Force -ErrorAction Stop } catch {} }
    }
    $n = CleanDir $dl 7
    foreach ($s in 'bits', 'wuauserv') { if ($was[$s]) { try { Start-Service -Name $s -ErrorAction Stop } catch {} } }
    Say 'ok' 'WU' "$n item(ns) removido(s) do cache do Windows Update."
}

Step 'TRIM' {
    $disks = @(Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object { $_.MediaType -eq 'SSD' -or $_.BusType -eq 'NVMe' })
    if ($disks.Count -eq 0) { Say 'skip' 'TRIM' 'Nenhum SSD detectado.'; return }
    if (-not (Due 'trim' 7)) { Say 'skip' 'TRIM' 'TRIM executado recentemente.'; return }
    $script:N++
    if ($Dry) { Say 'chg' 'TRIM' 'Pendente: TRIM semanal.'; return }
    $n = 0
    foreach ($d in $disks) {
        foreach ($p in @(Get-Partition -DiskNumber $d.DeviceId -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter })) {
            try { Optimize-Volume -DriveLetter $p.DriveLetter -ReTrim -ErrorAction Stop; $n++ } catch {}
        }
    }
    Mark 'trim'
    Say 'ok' 'TRIM' "TRIM executado em $n volume(s) SSD."
}

Step 'APPX' {
    $core = 'Microsoft.WindowsStore', 'Microsoft.StorePurchaseApp', 'Microsoft.DesktopAppInstaller', 'Microsoft.Windows.ShellExperienceHost', 'Microsoft.Windows.StartMenuExperienceHost', 'MicrosoftWindows.Client.CBS', 'Microsoft.SecHealthUI', 'Microsoft.UI.Xaml*', 'Microsoft.VCLibs*', 'Microsoft.WindowsAppRuntime*', 'Microsoft.NET.Native*'
    $pk = @()
    foreach ($x in $core) { $pk += @(Get-AppxPackage -AllUsers -Name $x -ErrorAction SilentlyContinue) }
    $bad = @($pk | Where-Object { $_.Status -ne 'Ok' -or -not $_.InstallLocation -or -not (Test-Path -LiteralPath (Join-Path $_.InstallLocation 'AppXManifest.xml')) })
    $fixed = 0
    foreach ($b in $bad) {
        $script:N++
        if ($Dry) { continue }
        $m = if ($b.InstallLocation) { Join-Path $b.InstallLocation 'AppXManifest.xml' } else { '' }
        if ($m -and (Test-Path -LiteralPath $m)) {
            try { Add-AppxPackage -DisableDevelopmentMode -Register $m -ErrorAction Stop; $fixed++ } catch { $script:Skipped++ }
        } else { $script:Skipped++ }
    }
    $store = @($pk | Where-Object { $_.Name -eq 'Microsoft.WindowsStore' })
    if ($store.Count -eq 0 -and $HasStore -and $Build -ge 19041 -and (Due 'wsreset' 7)) {
        if ($Dry) { $script:N++; Say 'chg' 'APPX' 'Pendente: reinstalar a Microsoft Store.' }
        elseif (NeedNet) {
            Mark 'wsreset'
            $null = Run 'wsreset.exe' @('-i')
            Say 'ok' 'APPX' 'Microsoft Store ausente: reinstalacao solicitada.'
        }
    }
    if ($bad.Count -eq 0) { Say 'skip' 'APPX' 'Apps do Shell e da Store saudaveis, nenhum reparo necessario.' }
    elseif ($Dry) { Say 'chg' 'APPX' ($bad.Count.ToString() + ' pacote(s) com problema pendente(s) de re-registro.') }
    else { Say 'ok' 'APPX' "$fixed de $($bad.Count) pacote(s) com problema re-registrado(s)." }
}

Step 'RELOGIO' {
    if (-not $HasStore) { Say 'skip' 'RELOGIO' 'Edicao sem Microsoft Store: app Relogio nao se aplica.'; return }
    if (@(Get-AppxPackage -AllUsers -Name 'Microsoft.WindowsAlarms' -ErrorAction SilentlyContinue).Count -gt 0) { Say 'skip' 'RELOGIO' 'App Relogio presente.'; return }
    if ($Dry) { $script:N++; Say 'chg' 'RELOGIO' 'Pendente: instalar o app Relogio.'; return }
    if (-not (Due 'clock_try' 3)) { Say 'skip' 'RELOGIO' 'Instalacao tentada recentemente. Nova tentativa em ate 3 dias.'; return }
    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) { Say 'warn' 'RELOGIO' 'winget indisponivel. Instale o app Relogio pela Microsoft Store.'; return }
    if (-not (NeedNet)) { Say 'warn' 'RELOGIO' 'Sem conectividade para instalar o app Relogio.'; return }
    Mark 'clock_try'
    $null = Run 'winget.exe' @('install', '--id', '9WZDNCRFJ3PR', '--source', 'msstore', '--accept-package-agreements', '--accept-source-agreements', '--silent', '--disable-interactivity')
    if (@(Get-AppxPackage -AllUsers -Name 'Microsoft.WindowsAlarms' -ErrorAction SilentlyContinue).Count -gt 0) { Say 'ok' 'RELOGIO' 'App Relogio instalado.' }
    else { Say 'warn' 'RELOGIO' 'Falha ao instalar o app Relogio.' }
}

Step 'GAME' {
    $n0 = $script:N
    RegSet 'HKCU\SOFTWARE\Microsoft\GameBar' 'AllowAutoGameMode' 1
    RegSet 'HKCU\SOFTWARE\Microsoft\GameBar' 'AutoGameModeEnabled' 1
    RegSet 'HKCU\System\GameConfigStore' 'GameDVR_Enabled' 0
    RegSet 'HKLM\SOFTWARE\Policies\Microsoft\Windows\GameDVR' 'AllowGameDVR' 0
    if (@(Get-AppxPackage -AllUsers -Name 'Microsoft.XboxGamingOverlay' -ErrorAction SilentlyContinue).Count -eq 0) {
        foreach ($p in 'ms-gamebar', 'ms-gamebarservices', 'ms-gamingoverlay') {
            $b = "HKLM\SOFTWARE\Classes\$p"
            RegSet $b '' "URL:$p" 'String'
            RegSet $b 'URL Protocol' '' 'String'
            RegSet $b 'NoOpenWith' '' 'String'
            RegSet "$b\shell\open\command" '' ('"' + $env:SystemRoot + '\System32\systray.exe"') 'String'
        }
    }
    Rep 'GAME' ($script:N - $n0) 'Game Mode ativo, Game DVR desabilitado e protocolos do Game Bar protegidos.' 'Game Mode e Game DVR ja estavam configurados.'
}

Step 'CHROME' {
    if (FindChrome) { Say 'skip' 'CHROME' 'Google Chrome ja esta instalado.'; return }
    if ($Dry) { $script:N++; Say 'chg' 'CHROME' 'Pendente: instalar o Google Chrome.'; return }
    if (-not (Due 'chrome_try' 0.25)) { Say 'skip' 'CHROME' 'Instalacao tentada ha pouco. Nova tentativa mais tarde.'; return }
    if (-not (NeedNet)) { Say 'warn' 'CHROME' 'Sem conectividade para instalar o Google Chrome.'; return }
    Mark 'chrome_try'
    $f = Join-Path $Dir 'chrome.msi'
    if (-not (GetFile 'https://dl.google.com/dl/chrome/install/googlechromestandaloneenterprise64.msi' $f 20MB)) { Say 'warn' 'CHROME' 'Falha ao baixar o instalador do Google Chrome.'; return }
    if (-not (SigOk $f 'Google')) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue; Say 'warn' 'CHROME' 'Assinatura digital do instalador invalida. Instalacao abortada.'; return }
    $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', ('"' + $f + '"'), '/qn', '/norestart') -Wait -PassThru
    Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    if ((FindChrome) -and ($p.ExitCode -eq 0 -or $p.ExitCode -eq 3010)) { Say 'ok' 'CHROME' 'Google Chrome instalado.' }
    else { Say 'warn' 'CHROME' ('Falha na instalacao do Google Chrome (codigo ' + $p.ExitCode + ').') }
}

Step 'WEBVIEW2' {
    $g = '{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    $ver = $null
    foreach ($p in "HKLM\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\$g", "HKLM\SOFTWARE\Microsoft\EdgeUpdate\Clients\$g", "HKCU\SOFTWARE\Microsoft\EdgeUpdate\Clients\$g") {
        $v = RegGet $p 'pv'
        if ($v -and $v -ne '0.0.0.0') { $ver = $v; break }
    }
    if ($ver) { Say 'skip' 'WEBVIEW2' "WebView2 Runtime presente ($ver)."; return }
    if ($Dry) { $script:N++; Say 'chg' 'WEBVIEW2' 'Pendente: instalar o WebView2 Runtime.'; return }
    if (-not (Due 'wv2_try' 0.25)) { Say 'skip' 'WEBVIEW2' 'Instalacao tentada ha pouco. Nova tentativa mais tarde.'; return }
    if (-not (NeedNet)) { Say 'warn' 'WEBVIEW2' 'Sem conectividade para instalar o WebView2 Runtime.'; return }
    Mark 'wv2_try'
    $f = Join-Path $Dir 'wv2setup.exe'
    if (-not (GetFile 'https://go.microsoft.com/fwlink/p/?LinkId=2124703' $f 1MB)) { Say 'warn' 'WEBVIEW2' 'Falha ao baixar o WebView2 Runtime.'; return }
    if (-not (SigOk $f 'Microsoft')) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue; Say 'warn' 'WEBVIEW2' 'Assinatura digital invalida. Instalacao abortada.'; return }
    $p = Start-Process -FilePath $f -ArgumentList @('/silent', '/install') -Wait -PassThru
    Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    if ($p.ExitCode -eq 0) { Say 'ok' 'WEBVIEW2' 'WebView2 Runtime instalado.' } else { Say 'warn' 'WEBVIEW2' ('Falha ao instalar o WebView2 Runtime (codigo ' + $p.ExitCode + ').') }
}

Step 'EDGE' {
    $n0 = $script:N
    RegSet 'HKLM\SOFTWARE\Policies\Microsoft\EdgeUpdate' 'Install{56EB18F8-B008-4CBD-B6D2-8C97FE7E9062}' 0
    RegSet 'HKLM\SOFTWARE\Policies\Microsoft\Edge' 'HideFirstRunExperience' 1
    $setups = @(EdgeSetups)
    $left = $setups.Count
    $outcome = 'ok'
    if ($setups.Count -gt 0) {
        if (-not ((FindChrome) -or (OtherBrowser))) {
            $outcome = 'nobrowser'
        } else {
            $script:N++
            if (-not $Dry) {
                foreach ($p in 'msedge', 'MicrosoftEdgeUpdate') { Get-Process -Name $p -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
                foreach ($s in $setups) {
                    try { $null = Start-Process -FilePath $s -ArgumentList @('--uninstall', '--system-level', '--verbose-logging', '--force-uninstall') -Wait -WindowStyle Hidden -PassThru } catch {}
                }
                $left = @(EdgeSetups).Count
                if ($left -gt 0) { $script:N--; $outcome = 'failed' }
            }
        }
    }
    if ($left -eq 0) {
        RegDelKey 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\msedge.exe'
        RegDelKey 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\msedge.exe'
    }
    if ($outcome -eq 'nobrowser') { Say 'warn' 'EDGE' 'Nenhum outro navegador instalado. Edge preservado para nao deixar o PC sem navegador.' }
    elseif ($outcome -eq 'failed') { Say 'warn' 'EDGE' 'O Windows nao permitiu remover o Edge nesta edicao/regiao. Reinstalacao automatica bloqueada por politica.' }
    else { Rep 'EDGE' ($script:N - $n0) 'Edge removido e reinstalacao automatica bloqueada.' 'Edge ausente e reinstalacao automatica ja bloqueada.' }
}

Step 'SPOTX' {
    $exe = Join-Path $env:APPDATA 'Spotify\Spotify.exe'
    $ver = ''
    if (Test-Path -LiteralPath $exe) { $ver = [string](Get-Item -LiteralPath $exe).VersionInfo.FileVersion }
    if (-not $State.ContainsKey('spotx') -and $ver -and (Test-Path -LiteralPath (Join-Path $Dir 'spotx.done'))) { Mark 'spotx' $ver }
    if ($ver -and $State.ContainsKey('spotx') -and $State['spotx'] -eq $ver) { Say 'skip' 'SPOTX' "SpotX ja aplicado a esta versao do Spotify ($ver)."; return }
    if ($Dry) { $script:N++; Say 'chg' 'SPOTX' 'Pendente: aplicar o SpotX.'; return }
    if (-not (Due 'spotx_try' 1)) { Say 'skip' 'SPOTX' 'Aplicacao tentada ha pouco. Nova tentativa em ate 24 horas.'; return }
    if (-not (NeedNet)) { Say 'warn' 'SPOTX' 'Sem conectividade para aplicar o SpotX.'; return }
    Mark 'spotx_try'
    $txt = $null
    $mirror = $false
    foreach ($u in 'https://raw.githubusercontent.com/SpotX-Official/SpotX/refs/heads/main/run.ps1', 'https://spotx-official.github.io/SpotX/run.ps1') {
        try {
            $c = [string](Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec 60).Content
            if ($c.Length -gt 5000 -and $c -match 'SpotX') { $txt = $c; break }
        } catch {}
        $mirror = $true
    }
    if (-not $txt) { Say 'warn' 'SPOTX' 'Nao foi possivel obter o script do SpotX.'; return }
    $t = Join-Path $Dir 'spotx_run.ps1'
    Set-Content -LiteralPath $t -Value $txt -Encoding UTF8
    $ar = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $t + '"'))
    if ($mirror) { $ar += '-m' }
    $ar += @('-new_theme', '-block_update_on', '-confirm_spoti_recomended_over')
    $me = (Get-Process -Id $PID).Path
    $p = Start-Process -FilePath $me -ArgumentList $ar -PassThru -NoNewWindow
    if (-not $p.WaitForExit(900000)) {
        try { $p.Kill() } catch {}
        Remove-Item -LiteralPath $t -Force -ErrorAction SilentlyContinue
        Say 'warn' 'SPOTX' 'SpotX excedeu 15 minutos e foi interrompido.'
        return
    }
    Remove-Item -LiteralPath $t -Force -ErrorAction SilentlyContinue
    if ($p.ExitCode -eq 0 -and (Test-Path -LiteralPath $exe)) {
        Mark 'spotx' ([string](Get-Item -LiteralPath $exe).VersionInfo.FileVersion)
        Say 'ok' 'SPOTX' 'SpotX aplicado ao Spotify.'
    } else {
        Say 'warn' 'SPOTX' ('Falha ao aplicar o SpotX (codigo ' + $p.ExitCode + ').')
    }
}

Write-Host ''
Write-Host '============================================================' -ForegroundColor Magenta
if ($Dry) {
    Say 'head' 'RESUMO' ("Verificacao concluida: $($script:N) item(ns) pendente(s). Execute sem /check para aplicar.")
} else {
    Say 'head' 'RESUMO' ("Concluido: $($script:N) ajuste(s) aplicado(s), $($script:Fails) falha(s). Log em $LogFile")
}
if ($script:Reboot -or (RebootPending)) { Say 'warn' 'RESUMO' 'Reinicie o PC para concluir servicos, paginacao, memoria e efeitos visuais.' }
Write-Host '============================================================' -ForegroundColor Magenta
Write-Host ''
try { if ($Mutex) { $Mutex.ReleaseMutex() } } catch {}
if ($script:Fails -gt 0) { exit 1 }
exit 0
