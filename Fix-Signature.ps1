<#
.SYNOPSIS
  Fix-Signature.ps1 v1.0 (2026-12-16)
  全新 Windows 11 上「脚本/程序签名」相关拦截的体检与修复。配合 setup-ssh 系列脚本使用。

.DESCRIPTION
  先分清是哪一种拦截，再动手。本脚本按下面 5 条口径判断（全部在本机实测过）：
    (1) "is not digitally signed. You cannot run this script" / "未进行数字签名"
        = 执行策略 AllSigned，或 RemoteSigned+文件带 MOTW。清 MOTW 就能解决后者。
    (2) "Windows 已保护你的电脑" / "发布者: 未知"  = SmartScreen(MOTW)，清 MOTW 即可。
    (3) UAC 弹窗显示"发布者: 未知" = .cmd/.bat 没有 Authenticode（这类文件签不了），
        只能买证书去签 exe 包装，或直接用它。
    (4) "离线负载未通过 Microsoft 签名校验（NotSigned）" = setup-ssh.ps1 自己的闸门，
        用 System32\OpenSSH 那套已签名负载重建包。
    (5) "此应用已被 Smart App Control 阻止" = SAC 开着，自签证书无效，只能关 SAC 或上 OV/EV 证书。

.PARAMETER Apply
  清 MOTW + 建自签代码签名证书 + 导入信任 + 签本目录 *.ps1 + 回读验证。
.PARAMETER SetPolicy
  额外把 LocalMachine 执行策略设为 RemoteSigned（需要管理员）。
.PARAMETER Diagnose
  只体检，不提问、不改动（给自动化/自检用）。
.PARAMETER Rollback
  删掉本脚本建的证书（走 certutil，普通账户即可）并还原被签过的 *.ps1。
.PARAMETER Path
  目标目录，默认本脚本所在目录。

.EXAMPLE
  .\Fix-Signature.ps1
  .\Fix-Signature.ps1 -Apply
  .\Fix-Signature.ps1 -Apply -SetPolicy
  .\Fix-Signature.ps1 -Rollback
#>

[CmdletBinding()]
param(
    [switch]$Apply,
    [switch]$Rollback,
    [switch]$Diagnose,
    [switch]$SetPolicy,
    [switch]$NoSign,
    [string]$Path = $PSScriptRoot,
    [string]$Subject = 'CN=SetupSSH-SelfSigned'
)

# 从 pwsh 7 里启动 powershell.exe 时，进程继承的 PSModulePath 可能让 5.1 加载到冲突的类型数据，
# 表现是 Get-ExecutionPolicy / Get-AuthenticodeSignature 报 'module could not be loaded'。把系统模块目录提到最前。
$sysMods = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\Modules'
if ($env:PSModulePath -notlike ('*' + $sysMods + '*')) { $env:PSModulePath = $sysMods + ';' + $env:PSModulePath }
else { $env:PSModulePath = $sysMods + ';' + ($env:PSModulePath -replace [regex]::Escape($sysMods + ';'), '') }

# 参数默认值用 $PSScriptRoot 在个别宿主里会拿到空串，这里再兜一层
if ([string]::IsNullOrEmpty($Path)) { $Path = $PSScriptRoot }
if ([string]::IsNullOrEmpty($Path)) { $Path = (Get-Location).Path }
$Path = [IO.Path]::GetFullPath($Path)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false } catch { }
try { $OutputEncoding = New-Object System.Text.UTF8Encoding $false } catch { }

$Script:Fail = 0
$Script:BakRoot = Join-Path $Path '_sig_backup'

function Write-Sec([string]$t) { Write-Host ''; Write-Host ('=== ' + $t + ' ===') -ForegroundColor Cyan }
function Write-Ok([string]$t)  { Write-Host ('   [OK] ' + $t) -ForegroundColor Green }
function Write-Warn2([string]$t) { Write-Host ('   [!] ' + $t) -ForegroundColor Yellow }
function Write-Bad([string]$t) { Write-Host ('   [X] ' + $t) -ForegroundColor Red; $Script:Fail = 1 }

$Script:PolicyErr = ''
function Get-PolicyRows {
    try {
        Get-ExecutionPolicy -List | ForEach-Object {
            [pscustomobject]@{ Scope = [string]$_.Scope; Policy = [string]$_.ExecutionPolicy }
        }
    } catch { $Script:PolicyErr = $_.Exception.Message; return @() }
}

function Get-SacState {
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy'
    $v = $null
    if (Test-Path $key) {
        try { $v = (Get-ItemProperty -Path $key -Name VerifiedAndReputablePolicyState -ErrorAction Stop).VerifiedAndReputablePolicyState } catch { $v = $null }
    }
    if ($null -eq $v) { return @{ Value = $null; Text = '读不到（键不存在）' } }
    if ($v -eq 0) { return @{ Value = 0; Text = '已关闭' } }
    if ($v -eq 1) { return @{ Value = 1; Text = '已开启（强制拦截）' } }
    if ($v -eq 2) { return @{ Value = 2; Text = '评估模式（可能拦截）' } }
    return @{ Value = $v; Text = ('未知值 ' + $v) }
}

function Test-MotW([string]$File) {
    try { $null = Get-Item -LiteralPath $File -Stream Zone.Identifier -ErrorAction Stop; return $true }
    catch { return $false }
}

$Script:SigErr = ''
function Get-SigInfo([string]$File) {
    try { return Get-AuthenticodeSignature -LiteralPath $File -ErrorAction Stop }
    catch { if (-not $Script:SigErr) { $Script:SigErr = $_.Exception.Message }; return $null }
}

function Get-TargetFiles {
    $out = @()
    foreach ($pat in @('*.ps1','*.cmd','*.bat')) {
        $out += @(Get-ChildItem -LiteralPath $Path -Filter $pat -File -ErrorAction SilentlyContinue)
    }
    return $out
}

function Show-Diagnosis {
    Write-Sec ('体检：' + $Path)
    Write-Host '  -- 执行策略（5 个作用域，MachinePolicy/UserPolicy 来自组策略，命令行 -ExecutionPolicy 改不动它）--'
    $rows = Get-PolicyRows
    if ($rows.Count -eq 0) { Write-Bad ('读不到执行策略: ' + $Script:PolicyErr) }
    else { $rows | ForEach-Object { Write-Host ('    ' + $_.Scope.PadRight(14) + $_.Policy) } }

    $mp = $rows | Where-Object { $_.Scope -eq 'MachinePolicy' }
    $up = $rows | Where-Object { $_.Scope -eq 'UserPolicy' }
    $eff = 'Undefined'
    foreach ($r in $rows) { if ($r.Policy -ne 'Undefined') { $eff = $r.Policy; break } }
    Write-Host ('    生效值: ' + $eff + '（含本进程的 -ExecutionPolicy 参数）')
    $def = 'Undefined'
    foreach ($r in $rows) { if ($r.Scope -ne 'Process' -and $r.Policy -ne 'Undefined') { $def = $r.Policy; break } }
    Write-Host ('    不带参数时的默认值: ' + $def + '（MachinePolicy > UserPolicy > CurrentUser > LocalMachine）')
    if (($mp -and $mp.Policy -ne 'Undefined') -or ($up -and $up.Policy -ne 'Undefined')) {
        Write-Warn2 '执行策略被组策略锁定，命令行参数改不动它；要改请找域管理员/本地组策略。'
    }

    $sac = Get-SacState
    Write-Host ('  -- 智能应用控制 Smart App Control: ' + $sac.Text)
    if ($sac.Value -eq 1 -or $sac.Value -eq 2) {
        Write-Warn2 'SAC 开着时，自签证书签出来的东西照样被拦，只有 CA 签发的证书才被接受。'
    }

    Write-Host '  -- 目标文件（签名状态 / MOTW 标记）--'
    $files = Get-TargetFiles
    if ($Script:SigErr) { Write-Bad ('读不到 Authenticode 状态: ' + $Script:SigErr) }
    if ($files.Count -eq 0) { Write-Warn2 ('目录里没有 .ps1/.cmd/.bat：' + $Path) }
    $motwCount = 0; $unsignedCount = 0
    foreach ($f in $files) {
        $motw = Test-MotW $f.FullName
        if ($motw) { $motwCount++ }
        $sig = Get-SigInfo $f.FullName
        $status = 'n/a'; $who = ''
        if ($sig) {
            $status = [string]$sig.Status
            if ($sig.SignerCertificate) { $who = [string]$sig.SignerCertificate.Subject }
            if ($sig.Status.ToString() -ne 'Valid') { $unsignedCount++ }
        } else { $unsignedCount++ }
        $line = '    ' + $f.Name.PadRight(28) + ('签名=' + $status).PadRight(22) + ('MOTW=' + $(if ($motw) { '有（会被策略/SmartScreen 拦）' } else { '无' }))
        if ($who) { $line = $line + '  签署者=' + $who }
        Write-Host $line
    }

    Write-Host '  -- 最近的 CodeIntegrity 拦截（3077=审计 3033=拦截，需要管理员才读得到）--'
    try {
        $ev = Get-WinEvent -LogName 'Microsoft-Windows-CodeIntegrity/Operational' -MaxEvents 40 -ErrorAction Stop |
              Where-Object { $_.Id -eq 3077 -or $_.Id -eq 3033 } | Select-Object -First 5
        if ($ev) { $ev | ForEach-Object { Write-Host ('    ' + $_.TimeCreated.ToString('MM-dd HH:mm') + ' 事件' + $_.Id + ' ' + ($_.Message -split "`r`n")[0]) } }
        else { Write-Host '    (最近没有相关拦截记录)' }
    } catch { Write-Host '    (读不到该日志：多半不是管理员)' }

    $ps1Unsigned = 0
    foreach ($f in $files) {
        if ($f.Extension -ne '.ps1') { continue }
        $s = Get-SigInfo $f.FullName
        if (-not $s -or [string]$s.Status -ne 'Valid') { $ps1Unsigned++ }
    }
    $hit = 0
    if ($sac.Value -eq 1) { Write-Bad '命中 (5)：SAC 开着。自签证书救不了，只能关 SAC 或上 CA 证书。'; $hit = 1 }
    if ($def -eq 'AllSigned') {
        Write-Bad '命中 (1) 的 AllSigned 分支：不带签名的 .ps1 一律被拒，清 MOTW 不够，必须 -Apply 真签名。'
        $hit = 1
    }
    if ($motwCount -gt 0) {
        Write-Bad ('命中 (1)+(2)：有 ' + $motwCount + ' 个文件带 MOTW。RemoteSigned/SmartScreen 就是看这个标记报“签名”错误的，-Apply 会清掉。')
        $hit = 1
    }
    if ($hit -eq 0) {
        if ($ps1Unsigned -gt 0) {
            Write-Ok ('默认策略是 ' + $def + '：本地 .ps1 没签名、又没有 MOTW，本来就能跑，这里没有拦截项。')
            Write-Host '  签名只在这两种情况下才需要：① 默认策略是 AllSigned；② 拷到别人的机器上被 MOTW 打标。'
        } else {
            Write-Ok '没有 MOTW，.ps1 签名也都有效，没有被策略挡住的文件。'
        }
    }
    Write-Host ''
    Write-Host '  下一步：'
    Write-Host '    .\Fix-Signature.ps1 -Apply              清 MOTW + 自签证书 + 签名 + 验证'
    Write-Host '    .\Fix-Signature.ps1 -Apply -SetPolicy   顺便把本机执行策略设为 RemoteSigned（管理员）'
    Write-Host '    .\Fix-Signature.ps1 -Rollback           撤销上面这些'
}

function Clear-MotW {
    Write-Sec '清除 MOTW（Mark-of-the-Web）'
    try {
        $all = @(Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction SilentlyContinue)
        $n = 0
        foreach ($f in $all) { if (Test-MotW $f.FullName) { Unblock-File -LiteralPath $f.FullName -ErrorAction SilentlyContinue; $n++ } }
        Write-Ok ('已解除 ' + $n + ' 个文件的 MOTW（共扫描 ' + $all.Count + ' 个）')
    } catch { Write-Bad ('清除 MOTW 失败: ' + $_.Exception.Message) }
}

function Set-PolicyRemoteSigned {
    Write-Sec '设置执行策略 LocalMachine = RemoteSigned'
    try {
        Set-ExecutionPolicy -Scope LocalMachine -ExecutionPolicy RemoteSigned -Force -ErrorAction Stop
        Write-Ok ('现在: ' + (Get-ExecutionPolicy -Scope LocalMachine))
    } catch {
        Write-Bad ('设置失败（多半不是管理员）: ' + $_.Exception.Message)
        Write-Host '      处置：右键此 .cmd → 以管理员身份运行，或用 -Apply 不加 -SetPolicy（默认不改策略）。'
    }
}

function Get-OrCreateCert {
    Write-Sec '代码签名证书'
    $c = Get-ChildItem Cert:\CurrentUser\My -ErrorAction SilentlyContinue |
         Where-Object { $_.Subject -eq $Subject -and $_.HasPrivateKey } | Select-Object -First 1
    if ($c) { Write-Ok ('复用已有证书: ' + $c.Thumbprint + ' / 到期 ' + $c.NotAfter.ToString('yyyy-MM-dd')) }
    else {
        try {
            $c = New-SelfSignedCertificate -Type CodeSigningCert -Subject $Subject `
                   -CertStoreLocation 'Cert:\CurrentUser\My' -KeyExportPolicy Exportable `
                   -KeyUsage DigitalSignature -NotAfter (Get-Date).AddYears(10) -ErrorAction Stop
            Write-Ok ('已创建自签证书: ' + $c.Thumbprint + ' / 到期 ' + $c.NotAfter.ToString('yyyy-MM-dd'))
        } catch { Write-Bad ('创建证书失败: ' + $_.Exception.Message); return $null }
    }
    return $c
}

function Add-CertTrust([System.Security.Cryptography.X509Certificates.X509Certificate2]$Cert) {
    Write-Sec '把证书装进本用户信任链'
    $cer = Join-Path $Path 'setup-ssh-codesign.cer'
    try { Export-Certificate -Cert $Cert -FilePath $cer -Force -ErrorAction Stop | Out-Null; Write-Ok ('已导出: ' + $cer) }
    catch { Write-Bad ('导出证书失败: ' + $_.Exception.Message); return }
    foreach ($store in @('Root','TrustedPublisher')) {
        try {
            Import-Certificate -FilePath $cer -CertStoreLocation ('Cert:\CurrentUser\' + $store) -ErrorAction Stop | Out-Null
            Write-Ok ('已导入 Cert:\CurrentUser\' + $store)
        } catch { Write-Bad ('导入 ' + $store + ' 失败: ' + $_.Exception.Message) }
    }
}

function Remove-ScriptSignature([string]$File) {
    $bytes = [IO.File]::ReadAllBytes($File)
    $latin1 = [Text.Encoding]::GetEncoding(28591)
    $txt = $latin1.GetString($bytes)
    $idx = $txt.LastIndexOf('# SIG # Begin signature block')
    if ($idx -lt 0) { return $false }
    $out = New-Object byte[] $idx
    [Array]::Copy($bytes, $out, $idx)
    [IO.File]::WriteAllBytes($File, $out)
    return $true
}

function Invoke-SignAll {
    Write-Sec '签名本目录 *.ps1'
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $bak = Join-Path $Script:BakRoot $stamp
    New-Item -ItemType Directory -Force -Path $bak | Out-Null
    $ps1 = @(Get-ChildItem -LiteralPath $Path -Filter '*.ps1' -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -ne $PSCommandPath })
    if ($ps1.Count -eq 0) { Write-Warn2 '目录里没有需要签名的 .ps1'; return }
    $cert = Get-OrCreateCert
    if (-not $cert) { return }
    Add-CertTrust $cert
    foreach ($f in $ps1) {
        Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $bak $f.Name) -Force
        if (Remove-ScriptSignature $f.FullName) { }
        try {
            $r = Set-AuthenticodeSignature -FilePath $f.FullName -Certificate $cert -ErrorAction Stop
            $st = [string]$r.Status
            if ($st -eq 'Valid') { Write-Ok ($f.Name + ' → Valid') } else { Write-Warn2 ($f.Name + ' → ' + $st + '（证书已装，重开一个 PowerShell 再看）') }
        } catch { Write-Bad ($f.Name + ' 签名失败: ' + $_.Exception.Message) }
    }
    Write-Ok ('原文件备份在: ' + $bak)
}

function Invoke-Verify {
    Write-Sec '回读验证'
    $ps1 = @(Get-ChildItem -LiteralPath $Path -Filter '*.ps1' -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -ne $PSCommandPath })
    foreach ($f in $ps1) {
        $sig = Get-SigInfo $f.FullName
        if ($sig -and [string]$sig.Status -eq 'Valid') { Write-Ok ($f.Name + ' 签名有效') }
        else { Write-Bad ($f.Name + ' 签名状态=' + $(if ($sig) { [string]$sig.Status } else { '读取失败' })) }
    }
    $b = [IO.File]::ReadAllBytes((Join-Path $Path 'setup-ssh.ps1'))
    if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { Write-Ok 'setup-ssh.ps1 的 UTF-8 BOM 还在（PowerShell 5.1 不会乱码）' }
    else { Write-Warn2 'setup-ssh.ps1 没有 BOM：5.1 下中文可能乱码，请复核' }
}

function Invoke-Apply {
    if (-not (Test-Path $Path)) { Write-Bad ('目录不存在: ' + $Path); return }
    Clear-MotW
    if ($SetPolicy) { Set-PolicyRemoteSigned }
    if ($NoSign) { Write-Warn2 '按 -NoSign 跳过签名' }
    else { Invoke-SignAll; Invoke-Verify }
    Write-Sec '完成'
    if ($Script:Fail -eq 0) { Write-Ok '本用户下签名链路已就绪。' }
    else { Write-Warn2 '有失败项，见上面标 [X] 的行。' }
    Write-Host '  注意：证书装在本用户（CurrentUser）里。换机器/换用户要重跑 -Apply。'
    Write-Host '        SAC 开着的话自签仍然被拦；UAC 对 .cmd 永远显示“未知发布者”，这与签名无关。'
}

function Invoke-Rollback {
    Write-Sec '回滚'
    $certs = @()
    foreach ($store in @('My','Root','TrustedPublisher','CA')) {
        $p = 'Cert:\CurrentUser\' + $store
        if (-not (Test-Path $p)) { continue }
        $certs += @(Get-ChildItem $p -ErrorAction SilentlyContinue | Where-Object { $_.Subject -eq $Subject })
    }
    if ($certs.Count -eq 0) { Write-Warn2 '没找到本脚本创建的证书' }
    $seen = @{}
    foreach ($c in $certs) {
        if ($seen[$c.Thumbprint]) { continue }
        $seen[$c.Thumbprint] = $true
        foreach ($store in @('My','Root','TrustedPublisher','CA')) {
            $null = & certutil.exe -user -delstore $store $c.Thumbprint 2>&1
        }
        Write-Ok ('已删除证书 ' + $c.Thumbprint)
    }
    $cer = Join-Path $Path 'setup-ssh-codesign.cer'
    if (Test-Path $cer) { Remove-Item -LiteralPath $cer -Force -ErrorAction SilentlyContinue; Write-Ok '已删除导出的 .cer' }
    if (Test-Path $Script:BakRoot) {
        $last = Get-ChildItem -LiteralPath $Script:BakRoot -Directory | Sort-Object Name -Descending | Select-Object -First 1
        if ($last) {
            foreach ($f in @(Get-ChildItem -LiteralPath $last.FullName -Filter '*.ps1' -File)) {
                Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $Path $f.Name) -Force
                Write-Ok ('已还原 ' + $f.Name + '（去掉签名块）')
            }
        }
    }
    Write-Host '  执行策略没动过；要还原就自己 Set-ExecutionPolicy -Scope LocalMachine -ExecutionPolicy <原值>。'
}

if ($Diagnose) { Show-Diagnosis; exit $Script:Fail }

if ($Rollback) { Invoke-Rollback; exit $Script:Fail }

if ($Apply) { Invoke-Apply; exit $Script:Fail }

Show-Diagnosis

$interactive = $true
try { if ([Console]::IsInputRedirected) { $interactive = $false } } catch { $interactive = $false }
if ($interactive) {
    Write-Host ''
    $ans = Read-Host '输入 1 = 现在修复   2 = 回滚   直接回车 = 退出'
    if ($ans -eq '1') { Invoke-Apply }
    elseif ($ans -eq '2') { Invoke-Rollback }
    else { Write-Host '未做任何改动。' }
}
exit $Script:Fail
