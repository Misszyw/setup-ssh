#requires -Version 5.1
<#
.SYNOPSIS
    Windows OpenSSH 一键安装与配置（服务端 + 客户端）。v8.4

.DESCRIPTION
    正常流程 8 步：
      1 环境预检（系统 / 待重启标记 / sshd 现状）
      2 安装 OpenSSH Server
        降级链：Add-WindowsCapability -> DISM -> 本地离线包 -> winget -> GitHub
      3 配置 sshd（主机密钥、sshd_config、SYSTEM 可读 ACL 规范化、sshd -t 校验）
      4 防火墙放行（TCP + 云安全组提示）
      5 登录账号（专用 SSH 账号 / 建号 / 启用 Administrator / 跳过）
      6 默认 Shell + 启动 sshd（启动失败时自动取证诊断）
      7 客户端配置（密钥对 + ssh-agent）
      8 验证并输出连接信息（端口 + TCP + 真实密钥登录自检）
    -Preflight / -Uninstall 为 2 步；-ClientOnly 为 4 步。

    v8.2 新增一键入口「一键部署.cmd」（等价于 -PreferOffline -AddSshUser -Port 22），
    双击一次完成三件事：用本地离线包装服务端（不碰 Windows Update）、建专用 ssh 账号、
    放行 22/tcp。setup-ssh.bat 的无参行为保持原样，两者互不影响。

    必须知道的四条平台事实（脚本里所有"奇怪"的写法都源于它们）：
      1) sshd 服务以 SYSTEM 运行，而 sshd -t / sshd -d 以管理员运行 —— 两者对主机私钥的
         白名单不同。主机私钥的 ACL 只能含 {SYSTEM, Administrators}，且文件 owner 也必须
         是其中之一；否则 SYSTEM 身份加载私钥时报
         "UNPROTECTED PRIVATE KEY FILE ... too open"，表现为
         「管理员 sshd -t 通过、服务却在 SCM 7034 秒退」。
      2) Windows 的 SYSTEM 不像 Linux root 那样绕过文件 ACL。authorized_keys 与 .ssh
         目录必须给 SYSTEM + Administrators 读权限，否则认证报
         "Permission denied (publickey)"（密码登录不读文件，所以只有密钥路径暴露问题）。
      3) 不要使用 Match Group administrators 块。实测：该块匹配到用户时鉴权子进程立即
         访问冲突崩溃（0xc0000005），客户端表现为 "Connection reset by peer"。统一走
         用户级 ~/.ssh/authorized_keys。
         注意 StrictModes no 绕不过第 2 条，它不是常规 StrictModes 检查。
      4) sshd 的家目录跟随注册表 ProfileList\<SID>\ProfileImagePath。若 C:\Users\<user>
         目录被事先创建过，Windows 会改注册 <user>.<COMPUTERNAME> 临时 profile，公钥就
         写到别的路径去了 —— 所以必须「先 LoadUserProfile，后写任何文件」。
      5) 修 ACL 不要用 `icacls /remove` 逐条摘：对**不可解析的 SID**（异机/域/已删账号）
         它恒 exit 1332 且摘不掉，而那正是"拷贝来的主机密钥"这个本源场景。
         另外 `/inheritance:r` 会把继承 ACE **复制成显式条目**留着。
         要“只留指定 SID”就用 .NET：SetAccessRuleProtection($true,$false) + AddAccessRule。

    版本历史、每个坑的实证过程见同目录 CHANGELOG.md（改脚本前请先读）。

      6) 内置防火墙规则 OpenSSH-Server-In-TCP 只对 Private 配置档生效（本机实测
         Profile=Private，而活动网络是 Public）。活动网络是公用/域时，22 端口
         看起来已放行、实际连不通 —— 所以要真正开放 22，必须自建 Profile=Any 的规则，
         不能拿内置规则的存在当放行证据。

.PARAMETER Port
    sshd 监听端口，默认 22。

.PARAMETER EnableAdmin
    启用内置 Administrator 并设置密码。

.PARAMETER CreateUser
    创建本地用户，格式 "用户名" 或 "用户名:密码"。

.PARAMETER AdminUser
    配合 -CreateUser，把新用户加入 Administrators 组。

.PARAMETER AddSshUser
    创建专用 SSH 登录账号（默认 ssh / ssh），启用并加入 Administrators 组。
    可用 -SshUserName / -SshUserPassword 覆盖。与 -SkipAccount 同时使用时后者优先。

.PARAMETER SshUserName
    -AddSshUser 的账号名，默认 ssh。

.PARAMETER SshUserPassword
    -AddSshUser 的密码，默认 ssh。留空则交互输入（非交互模式随机生成）。

.PARAMETER AdminPassword
    -EnableAdmin 时给内置 Administrator 设置的密码；留空则交互输入/随机生成。

.PARAMETER SkipAccount
    跳过账号配置（自建密钥登录或已有可用账号时使用）。

.PARAMETER ClientOnly
    只做客户端配置（生成密钥、ssh-agent），不安装服务端。

.PARAMETER DefaultShell
    PowerShell / Cmd / Keep（默认 Keep）。

.PARAMETER NoFirewall
    跳过防火墙配置。

.PARAMETER NoKeygen
    跳过密钥对生成。

.PARAMETER Preflight
    只读预检，不修改任何东西。

.PARAMETER Uninstall
    停用并删除 sshd 服务与配置。

.PARAMETER RebootNow
    安装处于「已暂存待重启」状态时，注册自动续跑任务并立即重启，
    重启登录后自动继续完成剩余配置。

.PARAMETER ResumeAfterReboot
    内部参数：由 RebootNow 注册的计划任务调用，用于重启后自动续跑。一般不需要手动指定。

.PARAMETER PreferOffline
    跳过联网路径（Add-WindowsCapability / DISM），优先用脚本目录里的离线包
    （OpenSSH-Offline-Bundle.zip 或解出的 payload 目录）完成服务端安装。
    无外网/被墙机器建议直接用它。未找到离线包时自动回退常规链路。

.PARAMETER PackagePath
    显式指定离线包路径（zip 或含 sshd.exe 的目录），优先于目录自动探测。

.EXAMPLE
    .\setup-ssh.ps1 -Preflight
    .\setup-ssh.ps1 -Port 2222 -SkipAccount
    .\setup-ssh.ps1 -CreateUser 'dev:P@ssw0rd'
    .\setup-ssh.ps1 -AddSshUser
    .\setup-ssh.ps1 -AddSshUser -SshUserName ops -SshUserPassword 'Ch@ngeMe123'
    .\setup-ssh.ps1 -PreferOffline
    .\setup-ssh.ps1 -PackagePath 'D:\pkg\OpenSSH-Win64.zip'
    .\setup-ssh.ps1 -ClientOnly
    .\setup-ssh.ps1 -RebootNow
    .\setup-ssh.ps1 -Uninstall

.NOTES
    日志：%TEMP%\setup-ssh-<时间戳>.log（每步都记，时间戳可定位卡点）。
    退出码：0 成功 / 1 失败 / 2 参数错误 / 4 需要重启（组件已暂存）。
#>
[CmdletBinding()]
param(
    [int]$Port = 22,
    [switch]$EnableAdmin,
    [string]$AdminPassword = "",
    [string]$CreateUser = "",
    [switch]$AdminUser,
    [switch]$AddSshUser,
    [string]$SshUserName = 'ssh',
    [string]$SshUserPassword = 'ssh',
    [switch]$SkipAccount,
    [switch]$ClientOnly,
    [ValidateSet('PowerShell', 'Cmd', 'Keep')]
    [string]$DefaultShell = 'Keep',
    [switch]$NoFirewall,
    [switch]$NoKeygen,
    [switch]$Preflight,
    [switch]$Uninstall,
    [switch]$RebootNow,
    [switch]$ResumeAfterReboot,
    [switch]$PreferOffline,
    [string]$PackagePath = "",
    [switch]$Help
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
# v7: PS5.1 (.NET Framework) 下 GitHub API/下载要求 TLS1.2，老系统默认协议可能不含
if ($PSVersionTable.PSEdition -ne 'Core') {
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
}
# v7.1: 预检/卸载（2 步）优先于客户端模式（4 步）判定
$script:TotalSteps     = if ($Preflight -or $Uninstall) { 2 } elseif ($ClientOnly) { 4 } else { 8 }
$script:StepNum        = 0
$script:StepTimer      = $null
$script:LogPath        = Join-Path $env:TEMP ("setup-ssh-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
# v8.1: 口令是否已在"连接信息"里打印过，避免结尾重复打印同一个口令。
$script:VerifyFailed   = $false    # 第 8 步自检失败时置位 -> 退出码非 0，不再一味 exit 0
$script:AppliedMarker = Join-Path $env:ProgramData 'setup-ssh\applied.sig'   # v8.1: 服务已加载哪个版本的配置
$script:PasswordShown = $false
# v8.3: 离线负载候选被拒的原因（Resolve-OfflinePayload 写入，第 2 步打印给用户）
$script:PayloadRejects = @()

#region ===== 函数 =====

# --- 输出与日志 ---
function Write-Ok   { param($m) Write-Host "[+] $m" -ForegroundColor Green; Log $m }
function Write-Warn { param($m) Write-Host "[!] $m" -ForegroundColor Yellow; Log "WARN: $m" }
function Write-Err  { param($m) Write-Host "[x] $m" -ForegroundColor Red;   Log "ERROR: $m" }
function Log {
    param($m)
    try { Add-Content -LiteralPath $script:LogPath -Value ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m) -Encoding UTF8 } catch { }
}

# v5: 解析「当前实际生效的 sshd.exe 路径」。
# 不要写死 System32\OpenSSH —— 官方独立版与 winget 都装在 Program Files\OpenSSH，
# 早期手工部署可能落在 ProgramData\OpenSSH。只认 System32 会导致：
#   1) 明明装好且服务在跑，脚本却判定「未安装」，重复折腾甚至误报「需要重启」
#   2) winget / 离线包装到 Program Files 后，用 System32 的路径去判断成败 → 永远 False
function Get-SshdExePath {
    $cands = @()
    # 1) 以服务注册的 ImagePath 为准（最权威）：剥掉引号与后面的启动参数
    $reg = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\sshd' -ErrorAction SilentlyContinue
    if ($reg -and $reg.ImagePath) {
        $p = $reg.ImagePath.Trim()
        if ($p -match '^\s*"([^"]+)"') { $p = $Matches[1] }
        elseif ($p -match '(\S+\.exe)') { $p = $Matches[1] }
        if ($p) { $cands += ($p -replace '/', '\') }
    }
    # 2) 常见安装位置
    $cands += (Join-Path $env:WINDIR 'System32\OpenSSH\sshd.exe')
    $cands += 'C:\Program Files\OpenSSH\sshd.exe'
    $cands += (Join-Path $env:ProgramData 'OpenSSH\sshd.exe')

    foreach ($c in $cands) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } }
    return $null
}

# v5: sshd_config 备份保留最近 N 份，避免反复运行把目录堆满
function Remove-OldBackup {
    param([string]$BasePath, [int]$Keep = 3)
    try {
        $old = @(Get-ChildItem (Split-Path $BasePath) -Filter ((Split-Path $BasePath -Leaf) + '.bak-*') -ErrorAction SilentlyContinue |
                 Sort-Object Name -Descending | Select-Object -Skip $Keep)
        foreach ($f in $old) { Remove-Item $f.FullName -Force -ErrorAction SilentlyContinue }
    } catch { }
}

# v7: 解析可用的 ssh-keygen.exe（优先系统内置，退 PATH）
function Get-SshKeygenPath {
    $c = Join-Path $env:WINDIR 'System32\OpenSSH\ssh-keygen.exe'
    if (Test-Path -LiteralPath $c) { return $c }
    $cmd = Get-Command ssh-keygen.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return 'ssh-keygen.exe'
}

# v7: 读取 OpenSSH 私钥头部 cipher 字段。
# 返回：'none' = 无口令；其余（如 aes256-ctr）= 带口令；
#       'unreadable' = 因权限读不到（ACL 问题，不能当成“密钥坏了”）；
#       $null = 非 OPENSSH 新格式（PEM 等）或解析失败，调用方应保守处理。
function Get-PrivateKeyCipher {
    param([string]$Path)
    try {
        $txt = [IO.File]::ReadAllText($Path)
        $m = [regex]::Match($txt, '(?s)-----BEGIN OPENSSH PRIVATE KEY-----(.*?)-----END OPENSSH PRIVATE KEY-----')
        if (-not $m.Success) { return $null }
        $b = [Convert]::FromBase64String(($m.Groups[1].Value -replace '\s', ''))
        if ($b.Length -lt 24) { return $null }
        $len = [System.BitConverter]::ToUInt32(@($b[18], $b[17], $b[16], $b[15]), 0)
        if ($len -lt 1 -or ($len + 19) -gt $b.Length) { return $null }
        return [Text.Encoding]::ASCII.GetString($b, 19, $len)
    } catch [System.UnauthorizedAccessException] { return 'unreadable' }
    catch [System.IO.IOException] { return 'unreadable' }
    catch { return $null }
}

# v7.1: 识别「加密的旧式 PEM 私钥」（Proc-Type: 4,ENCRYPTED / DEK-Info 头）。
# sshd 同样加载不了这类密钥，但它不是 OPENSSH 新格式、Get-PrivateKeyCipher 返回 $null；
# 未加密 PEM 返回 $false（可正常加载，应保守跳过不动）。
function Test-PrivateKeyEncryptedPem {
    param([string]$Path)
    try {
        $head = (Get-Content -LiteralPath $Path -TotalCount 40 -ErrorAction Stop) -join "`n"
        return [bool]($head -match '(?m)^Proc-Type:\s*4,ENCRYPTED' -or $head -match '(?m)^DEK-Info:')
    } catch { return $false }
}

# v8.1: 用 .NET 精确重建 DACL —— 断继承、不保留副本、只留指定 SID，一次成形。
# 为何不用 icacls（均为实测结论）：
#   1) 对孤儿 SID（异机/域/已删账号）`/remove:g|:d "*SID"` 恒 exit 1332，搞不掉；
#      而那正是“从别的机器拷贝主机密钥”这个本源场景。
#   2) `/reset` 会恢复继承，紧跟 `/inheritance:r` 又把继承 ACE **复制成显式条目**留着
#      （实测：终态仍含创建者用户 ACE → sshd 依旧报 too open）。
# SetAccessRuleProtection($true,$false) 才是真正的“断继承且不保留”，不会有残留。
function Set-AclExact {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string[]]$SidList,
        [string]$Rights = 'FullControl',
        [switch]$IsDir
    )
    try {
        $acl = if ($IsDir) { New-Object System.Security.AccessControl.DirectorySecurity }
               else        { New-Object System.Security.AccessControl.FileSecurity }
        $acl.SetAccessRuleProtection($true, $false)
        $inherit = if ($IsDir) { 'ContainerInherit, ObjectInherit' } else { 'None' }
        foreach ($sid in $SidList) {
            $id = New-Object System.Security.Principal.SecurityIdentifier($sid)
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($id, $Rights, $inherit, 'None', 'Allow')))
        }
        # 只写 DACL，**不写 owner**：Set-Acl 是原子的，把 SetOwner 混进去会让整次操作失败
        # （非提权时 “The security identifier is not allowed to be the owner of this object”），
        # 结果连 DACL 都没改成 —— 那就是“看起来修了、其实没修”。
        Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
        return $true
    } catch {
        Log "Set-AclExact($Path) failed: $($_.Exception.Message)"
        return $false
    }
}

# 单独改 owner（icacls 只动 owner，不碰 DACL）。需管理员或 SeRestorePrivilege，失败时回读为 $false。
function Set-ObjectOwner {
    param([Parameter(Mandatory)][string]$Path, [string]$Sid = 'S-1-5-32-544')
    try {
        & icacls.exe $Path /setowner "*$Sid" 2>&1 | Out-Null
        $o = (Get-Acl -LiteralPath $Path).GetOwner([Security.Principal.SecurityIdentifier]).Value
        return ($o -eq $Sid)
    } catch { return $false }
}

# v8.1: 主机私钥 ACL 是否达标 —— 这是“是否真的修好了”的唯一判据（命令退出码不是）。
# 要求：a) ACE 集合**恰好**是 {SYSTEM, Administrators} 且都是 Allow+FullControl；
#       b) owner 也是两者之一。
function Test-PrivateKeyAclCompliant {
    param([Parameter(Mandatory)][string]$Path)
    $keep = @('S-1-5-18', 'S-1-5-32-544')
    try {
        $acl = Get-Acl -LiteralPath $Path
        $ownerSid = $null
        try { $ownerSid = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value } catch { return $false }
        if (-not $ownerSid -or ($keep -notcontains $ownerSid)) { return $false }
        $have = @{}
        foreach ($ace in @($acl.Access)) {
            if ($ace.AccessControlType -ne 'Allow') { return $false }
            $sid = $null
            try { $sid = $ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { return $false }
            if ($keep -notcontains $sid) { return $false }
            if (($ace.FileSystemRights -band [Security.AccessControl.FileSystemRights]::FullControl) -ne [Security.AccessControl.FileSystemRights]::FullControl) { return $false }
            $have[$sid] = $true
        }
        return [bool]($have['S-1-5-18'] -and $have['S-1-5-32-544'])
    } catch { return $false }
}

# v8.1: 配置/主机密钥的指纹（内容哈希）+ 重启后写盘标记。
# 判据不看“我这一趟有没有写字节”，也不看进程 StartTime（部分环境读不到，如沙箱/权限受限），
# 而是“运行中的 sshd 当初加载的指纹 == 磁盘现在的指纹”。
# 好处：任何来源的漂移（本脚本写了没重启、人工改过、从别的机器拷来）都会在下一次运行自动纠正。
function Get-SshdStateSignature {
    param([string]$CfgPath, [string]$DataDir)
    $parts = @()
    if ($CfgPath -and (Test-Path -LiteralPath $CfgPath)) {
        try { $parts += 'cfg:' + (Get-FileHash -LiteralPath $CfgPath -Algorithm SHA256).Hash } catch { $parts += 'cfg:unreadable' }
    }
    if ($DataDir -and (Test-Path -LiteralPath $DataDir)) {
        foreach ($f in @(Get-ChildItem -LiteralPath $DataDir -Filter 'ssh_host_*_key' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
            try { $parts += ($f.Name + ':' + (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash) } catch { $parts += ($f.Name + ':unreadable') }
        }
    }
    return ($parts -join '|')
}

function Test-SshdRestartNeeded {
    param([string]$CfgPath, [string]$DataDir, [string]$MarkerPath)
    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if (-not $svc -or $svc.Status -ne 'Running') { return $true }
    if (-not $MarkerPath) { return $true }
    $now = Get-SshdStateSignature -CfgPath $CfgPath -DataDir $DataDir
    if (-not $now) { return $true }
    $prev = $null
    try { if (Test-Path -LiteralPath $MarkerPath) { $prev = ([IO.File]::ReadAllText($MarkerPath)).Trim() } } catch { }
    return ($prev -ne $now)
}

# 重启成功后立刻调用：把当前指纹记为“服务已加载”。写失败不影响主流程。
function Set-SshdStateMarker {
    param([string]$CfgPath, [string]$DataDir, [string]$MarkerPath)
    if (-not $MarkerPath) { return }
    try {
        $dir = Split-Path $MarkerPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        [IO.File]::WriteAllText($MarkerPath, (Get-SshdStateSignature -CfgPath $CfgPath -DataDir $DataDir), (New-Object Text.ASCIIEncoding))
    } catch { Log "write applied-marker failed: $($_.Exception.Message)" }
}

# v7.2/v7.4: 确保 sshd 数据目录 / sshd_config / 主机密钥的 SYSTEM 可读性。
# 主机私钥要求（本机 15:44/15:46 实证）：ACL 只含 {SYSTEM, Administrators} 且 owner 也是其中之一，
# 否则 SYSTEM 身份加载私钥报 UNPROTECTED PRIVATE KEY FILE，表现为服务 SCM 7034 秒退。
# v8.1 重大修正：不再逐 SID `/remove`。孤儿 SID（异机/域/已删账号）上 icacls 恒 exit 1332
#   摘不掉（实测），函数却当成修好了 —— 而那正是“从别的机器拷贝密钥”这个本源场景。
#   改为 /reset 重建 DACL，然后回读验收；验收不过就明确报错，绝不打印成功。
function Ensure-SshDataAcls {
    param([string]$DataDir, [string]$CfgPath)
    $fixed = @()
    $failed = @()
    $keep = @('S-1-5-18', 'S-1-5-32-544')   # SYSTEM / Administrators

    if ($DataDir -and (Test-Path -LiteralPath $DataDir)) {
        foreach ($kf in @(Get-ChildItem -LiteralPath $DataDir -Filter 'ssh_host_*_key' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })) {
            try {
                $needFix = $false
                $have = @{}
                $aclObj = Get-Acl -LiteralPath $kf
                try {
                    $ownerSid = $aclObj.GetOwner([Security.Principal.SecurityIdentifier]).Value
                    if ($ownerSid -and ($keep -notcontains $ownerSid)) { $needFix = $true }
                } catch { }
                foreach ($ace in @($aclObj.Access)) {
                    try {
                        $sid = $ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value
                        if ($ace.AccessControlType -eq 'Allow') { $have[$sid] = $true }
                        if ($keep -notcontains $sid -or $ace.AccessControlType -ne 'Allow') { $needFix = $true }
                    } catch { $needFix = $true }
                }
                if (-not ($have['S-1-5-18'] -and $have['S-1-5-32-544'])) { $needFix = $true }
                if ($needFix) {
                    # v8.1: 精确重建 DACL（不再逐 SID 摘，也不依赖 /reset 后的继承副本）
                    $null = Set-AclExact -Path $kf -SidList @('S-1-5-18', 'S-1-5-32-544')
                    $ownerNow = $null
                    try { $ownerNow = (Get-Acl -LiteralPath $kf).GetOwner([Security.Principal.SecurityIdentifier]).Value } catch { }
                    if (-not $ownerNow -or ($keep -notcontains $ownerNow)) {
                        $null = Set-ObjectOwner -Path $kf -Sid 'S-1-5-32-544'
                    }
                    # 回读验收 —— 不达标就计入 $failed，不再谎报“已规范化”
                    if (Test-PrivateKeyAclCompliant -Path $kf) { $fixed += $kf }
                    else {
                        $failed += $kf
                        $nowOwner = ''
                        $nowAces = @()
                        try {
                            $a = Get-Acl -LiteralPath $kf
                            $nowOwner = $a.GetOwner([Security.Principal.SecurityIdentifier]).Value
                            $nowAces = @($a.Access | ForEach-Object { $_.IdentityReference.Value })
                        } catch { }
                        Write-Err "主机私钥 ACL 未能规范化: $kf"
                        Write-Host "    owner=$nowOwner ; ACE=$($nowAces -join ', ')" -ForegroundColor DarkYellow
                        Write-Host "    需要求：owner = SYSTEM/Administrators，ACE 只有这两条。需管理员权限。" -ForegroundColor DarkYellow
                    }
                }
            } catch { }
        }
    }

    # 数据目录 / sshd_config：SYSTEM 可读即可（缺才补，不收紧）
    $targets2 = @()
    if ($DataDir -and (Test-Path -LiteralPath $DataDir)) { $targets2 += $DataDir }
    if ($CfgPath -and (Test-Path -LiteralPath $CfgPath)) { $targets2 += $CfgPath }
    foreach ($t in $targets2) {
        try {
            $isDir = (Get-Item -LiteralPath $t).PSIsContainer
            $hasSystem = $false
            foreach ($ace in @((Get-Acl -LiteralPath $t).Access)) {
                try {
                    if ($ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-18') { $hasSystem = $true; break }
                } catch { }
            }
            if (-not $hasSystem) {
                if ($isDir) { & icacls.exe $t /grant '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' 2>&1 | Out-Null }
                else        { & icacls.exe $t /grant '*S-1-5-18:F' '*S-1-5-32-544:F' 2>&1 | Out-Null }
                $fixed += $t
            }
        } catch { }
    }
    if ($fixed.Count) { Write-Warn ("已规范化 sshd 密钥/配置 ACL（主机私钥 = 仅 SYSTEM + Administrators）: " + ($fixed -join '; ')) }
    if ($failed.Count) { Write-Err ("以下主机密钥 ACL 仍不达标（sshd 以 SYSTEM 运行时会拒载）: " + ($failed -join '; ')) }
    $script:AclUnfixable = @($failed)
    return $fixed.Count
}

# v7: 生成「空口令」密钥对，跨 Windows PowerShell 5.1 / PowerShell 7 一致 —— 见文件头 v7【1】。
# 宿主差异实测矩阵（2026-10-16 本机）:
#   & exe -N '""'            → PS5.1: 空口令 ✓ / pwsh7: 把 "" 两字符当口令 → aes256-ctr ✗
#   & exe -N ''              → pwsh7: 空口令 ✓ / PS5.1: 空串被吞、-q 被当成口令 ✗
# v7.1: 首选路径为 Start-Process 直拉（不经 shell；实测两宿主 cipher=none，% 保持字面）。
#   审查实测原 cmd.exe /c 拼行写法会把路径/注释里的 % 再展开一次（%USERNAME% 被替换、
#   可被环境变量值里的 " 与 & 越出引号执行命令）——已弃用 shell 路线。
# 三种写法依次尝试；每次生成后要求「退出码 0 + 私钥 cipher=none + .pub 已存在」三项全过，
# 失败清掉重试；全败返回 $false。
function New-EmptyPassphraseKey {
    param(
        [Parameter(Mandatory)][string]$KeyType,
        [Parameter(Mandatory)][string]$KeyPath,
        [int]$Bits = 0,
        [string]$Comment = ''
    )
    # 真实路径/注释不可能含双引号；含则拒绝（防止参数字符串被越出）
    if ($KeyPath -match '"' -or $Comment -match '"') { return $false }
    $exe = Get-SshKeygenPath
    $q = '"'
    $verify = {
        param([int]$ExitCode)
        if ($ExitCode -ne 0) { return $false }
        if (-not (Test-Path -LiteralPath $KeyPath)) { return $false }
        if (-not (Test-Path -LiteralPath "$KeyPath.pub")) { return $false }
        return ((Get-PrivateKeyCipher $KeyPath) -eq 'none')
    }
    $clear = {
        foreach ($f in @($KeyPath, "$KeyPath.pub")) {
            if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
        }
    }

    # 策略 1（首选）: Start-Process 直拉（不经 shell，无 %/元字符展开）
    & $clear
    $argStr = (@('-q', '-t', $KeyType) + $(if ($Bits -gt 0) { @('-b', "$Bits") } else { @() }) +
                @('-f', ($q + $KeyPath + $q), '-N', ($q + $q)) +
                $(if ($Comment) { @('-C', ($q + $Comment + $q)) } else { @() })) -join ' '
    $p = Start-Process -FilePath $exe -ArgumentList $argStr -NoNewWindow -Wait -PassThru -ErrorAction SilentlyContinue
    if ($p -and (& $verify ([int]$p.ExitCode))) { return $true }

    # 策略 2: PS 原生 -N '""'（Windows PowerShell 5.1 语义）
    & $clear
    $a = @('-q', '-t', $KeyType); if ($Bits -gt 0) { $a += @('-b', "$Bits") }
    $a += @('-f', $KeyPath, '-N', '""'); if ($Comment) { $a += @('-C', $Comment) }
    & $exe @a 2>&1 | Out-Null
    if (& $verify ([int]$LASTEXITCODE)) { return $true }

    # 策略 3: PS 原生 -N ''（PowerShell 7 语义）
    & $clear
    $a = @('-q', '-t', $KeyType); if ($Bits -gt 0) { $a += @('-b', "$Bits") }
    $a += @('-f', $KeyPath, '-N', ''); if ($Comment) { $a += @('-C', $Comment) }
    & $exe @a 2>&1 | Out-Null
    return (& $verify ([int]$LASTEXITCODE))
}

# v7: 解析本地离线负载目录（含 sshd.exe）。候选：显式 -PackagePath（zip 或目录）→
# 脚本目录下的常见布局（bundle zip / 解出的 payload / Win64 zip）→ 上级目录的 bundle zip。
# 全新系统常无外网或被墙：有离线负载即可不依赖 WU / winget / GitHub 完成安装。
# v8.3: 校验一个 payload 目录能否在无人值守下使用（sshd.exe 需为有效的 Microsoft 签名）。
# 返回 @{ Trusted; Status; Subject; Reason }，任何情况都不抛异常。
# 闸门本身不放宽（安全水位不动）：只把「拒收」从"整条离线链路直接死掉"改成"跳过这一份，继续看下一份"。
function Test-PayloadSignature {
    param([string]$Dir)
    $exe = if ($Dir) { Join-Path $Dir 'sshd.exe' } else { '' }
    if (-not $exe -or -not (Test-Path -LiteralPath $exe -PathType Leaf)) {
        return @{ Trusted = $false; Status = 'Missing'; Subject = ''; Reason = '目录内没有 sshd.exe' }
    }
    try {
        $sig  = Get-AuthenticodeSignature -LiteralPath $exe -ErrorAction Stop
        $subj = ''
        if ($sig.SignerCertificate) { $subj = [string]$sig.SignerCertificate.Subject }
        $ok = ($sig.Status -eq 'Valid') -and ($subj -match 'Microsoft')
        if ($ok) { $reason = '签名有效（Microsoft）' }
        elseif ($subj) { $reason = ('签名=' + $sig.Status + '，签署者=' + $subj) }
        else { $reason = ('签名=' + $sig.Status + '，无签署者（未签名）') }
        return @{ Trusted = $ok; Status = [string]$sig.Status; Subject = $subj; Reason = $reason }
    } catch {
        return @{ Trusted = $false; Status = 'Error'; Subject = ''; Reason = ('签名校验异常: ' + $_.Exception.Message) }
    }
}

# v8.3: 只清理本脚本自己在 %TEMP% 下解出来的 openssh-payload-* 整棵目录，绝不碰其它路径。
# 注意：Install-FromPayload 拿到的是解压出来的 bundle 内的 payload 子目录，
# 所以必须向上找到 %TEMP% 下那一层 openssh-payload-* 再整棵删；
# 原实现直接删 $PayloadDir（= payload 子目录），临时根目录连同 config/README 一直留着
# 实测残留：16:12 / 16:22 两坨各 8.2 MB（21 个文件）。
function Remove-OwnedTempPayload {
    param([string]$Dir)
    if (-not $Dir) { return }
    $full = $null
    try { $full = [IO.Path]::GetFullPath($Dir) } catch { return }
    $tmpRoot = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\')
    $own = $null
    $cur = $full.TrimEnd('\')
    while ($cur -and $cur.Length -gt $tmpRoot.Length) {
        $parent = [IO.Path]::GetDirectoryName($cur)
        if (-not $parent) { break }
        if ([string]::Equals($parent.TrimEnd('\'), $tmpRoot, [StringComparison]::OrdinalIgnoreCase) -and
            ([IO.Path]::GetFileName($cur) -like 'openssh-payload-*')) { $own = $cur; break }
        $cur = $parent.TrimEnd('\')
    }
    if (-not $own) { return }   # 不在 %TEMP%\openssh-payload-* 之下：一概不动
    Remove-Item -LiteralPath $own -Recurse -Force -ErrorAction SilentlyContinue
}

function Resolve-OfflinePayload {
    param([string]$ExplicitPath = "")
    $here = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
    $cands = @(
        (Join-Path $here 'OpenSSH-Offline-Bundle'),
        (Join-Path $here 'payload'),
        (Join-Path $here 'OpenSSH-Win64')
    )
    $zips = @(
        (Join-Path $here 'OpenSSH-Offline-Bundle.zip'),
        (Join-Path $here 'OpenSSH-Win64.zip'),
        (Join-Path (Split-Path $here -Parent) 'OpenSSH-Offline-Bundle.zip')
    )
    if ($ExplicitPath) {
        if (Test-Path -LiteralPath $ExplicitPath -PathType Container) { $cands = @($ExplicitPath) + $cands }
        else { $zips = @($ExplicitPath) + $zips }
    }
    # v8.3: 逐候选校验，坏的一份不再阻断后面的好包。
    # 原实现返回"第一个含 sshd.exe 的候选"且不校验：旁边若有过期/未签名的
    # OpenSSH-Offline-Bundle 目录，会一直选中它，被闸门拒收后整条离线链路即告失败
    # （即使同一目录下就躺着新版签名 zip）。
    $script:PayloadRejects = @()
    $trustAll = [bool]$ExplicitPath     # 显式 -PackagePath = 人工确认，跳过签名校验
    $result = $null

    foreach ($c in $cands) {
        if (-not $c) { continue }
        foreach ($sub in @('', 'payload')) {
            $d = if ($sub) { Join-Path $c $sub } else { $c }
            if (-not (Test-Path -LiteralPath (Join-Path $d 'sshd.exe'))) { continue }
            if ($trustAll) { $result = $d; break }
            $v = Test-PayloadSignature -Dir $d
            if ($v.Trusted) { $result = $d; break }
            $script:PayloadRejects += ('目录 ' + $d + ' 不可用：' + $v.Reason)
            Log ('payload candidate rejected (dir): ' + $d + ' : ' + $v.Reason)
            break
        }
        if ($result) { break }
    }
    if (-not $result) {
        foreach ($z in $zips) {
            if (-not $z -or -not (Test-Path -LiteralPath $z -PathType Leaf)) { continue }
            $ex = $null
            try {
                $ex = Join-Path $env:TEMP ('openssh-payload-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
                Expand-Archive -LiteralPath $z -DestinationPath $ex -Force -ErrorAction Stop
                Log "offline payload extracted: $z -> $ex"
                # v7.1: 含多架构时优先 Win64（原「递归取第一个」可能选中 Win32）
                $hits = @(Get-ChildItem -LiteralPath $ex -Recurse -Filter 'sshd.exe' -File -ErrorAction SilentlyContinue)
                if ($hits.Count -eq 0) {
                    $script:PayloadRejects += ('压缩包 ' + $z + ' 不可用：包内没有 sshd.exe')
                    Log ('payload candidate rejected (zip, no sshd.exe): ' + $z)
                    Remove-OwnedTempPayload -Dir $ex
                    continue
                }
                $best = @($hits | Where-Object { $_.FullName -match 'Win64' -and $_.FullName -notmatch 'Win32' } | Select-Object -First 1)
                if (-not $best.Count) { $best = @($hits | Select-Object -First 1) }
                $dir = $best[0].DirectoryName
                if ($trustAll) { $result = $dir; break }
                $v = Test-PayloadSignature -Dir $dir
                if ($v.Trusted) { $result = $dir; break }
                $script:PayloadRejects += ('压缩包 ' + $z + ' 不可用：' + $v.Reason)
                Log ('payload candidate rejected (zip): ' + $z + ' : ' + $v.Reason)
                Remove-OwnedTempPayload -Dir $ex
            } catch {
                Log "offline payload extract failed: $z : $($_.Exception.Message)"
                $script:PayloadRejects += ('压缩包 ' + $z + ' 解压失败：' + $_.Exception.Message)
                Remove-OwnedTempPayload -Dir $ex
            }
        }
    }
    if ($result) { Log "offline payload resolved: $result" }
    # v7.1: 显式指定的路径不可用时明确告警（不再静默改用其它候选）
    elseif ($ExplicitPath) { Write-Warn "指定的离线包不可用（zip 或含 sshd.exe 的目录）: $ExplicitPath" }
    if (-not $result -and $script:PayloadRejects.Count) {
        foreach ($r in $script:PayloadRejects) { Write-Warn ('离线负载候选被拒：' + $r) }
    }
    return $result
}

# v7: 从离线负载安装 OpenSSH Server（复制到 System32\OpenSSH，与系统内置布局一致）。
# v7.1: 默认校验负载内 sshd.exe 的 Microsoft Authenticode 签名（-TrustPayload 跳过，
#       显式 -PackagePath 视为已人工确认）；注册后复核服务（防"复制成功但服务没注册"
#       的假成功）；补建 ssh-agent 服务；sc.exe 改免内嵌引号写法（pwsh7 会把引号转义成
#       字面 \" 传参）；成功后清理临时解压目录。返回 sshd.exe 路径，失败返回 $null。
function Install-FromPayload {
    param([string]$PayloadDir, [switch]$TrustPayload)
    if (-not $PayloadDir -or -not (Test-Path -LiteralPath (Join-Path $PayloadDir 'sshd.exe'))) { return $null }
    if (-not $TrustPayload) {
        try {
            $sig = Get-AuthenticodeSignature -LiteralPath (Join-Path $PayloadDir 'sshd.exe') -ErrorAction Stop
            if ($sig.Status -ne 'Valid' -or -not ($sig.SignerCertificate -and $sig.SignerCertificate.Subject -match 'Microsoft')) {
                Write-Warn "离线负载未通过 Microsoft 签名校验（$($sig.Status)），已拒绝自动使用；如确认来源可信请用 -PackagePath 显式指定"
                return $null
            }
        } catch {
            Write-Warn "离线负载签名校验失败（$($_.Exception.Message)），已拒绝自动使用"
            return $null
        }
    }
    try {
        $dst = Join-Path $env:WINDIR 'System32\OpenSSH'
        $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne 'Stopped') { Stop-Service sshd -Force -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 400 }
        if (-not (Test-Path -LiteralPath $dst)) { New-Item -ItemType Directory -Force -Path $dst | Out-Null }
        Copy-Item -Path (Join-Path $PayloadDir '*') -Destination $dst -Recurse -Force -ErrorAction Stop
        $sshdFull = Join-Path $dst 'sshd.exe'
        $setupScript = Join-Path $dst 'install-sshd.ps1'
        if (Test-Path -LiteralPath $setupScript) {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setupScript 2>&1 | Out-Null
            Log "payload: ran install-sshd.ps1 (exit=$LASTEXITCODE)"
        } else {
            $null = Register-SshdService -SshdExe $sshdFull
            Log "payload: sc create sshd"
        }
        # v7.1: 复核服务（失败时第 6 步会再兜底重试，但这里必须可见）
        if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
            Write-Warn "sshd 服务未注册成功（binPath=$sshdFull），后续步骤将重试"
        }
        # v7.1: 离线新装补齐 ssh-agent 服务（能力/官方包路径通常会带，本路径需要自己建）
        $agentExe = Join-Path $dst 'ssh-agent.exe'
        if ((Test-Path -LiteralPath $agentExe) -and -not (Get-Service ssh-agent -ErrorAction SilentlyContinue)) {
            & sc.exe create ssh-agent binPath= $agentExe start= demand DisplayName= 'OpenSSH Authentication Agent' obj= LocalSystem 2>&1 | Out-Null
            Log "payload: sc create ssh-agent (exit=$LASTEXITCODE)"
        }
        return (Get-SshdExePath)
    } catch {
        Log "Install-FromPayload failed: $($_.Exception.Message)"
        return $null
    } finally {
        # v8.3: 成败都清理本次解压出来的临时目录（原实现只在成功路径清理，失败残留约 4MB/次）
        Remove-OwnedTempPayload -Dir $PayloadDir
    }
}
# v6: 解析「sshd 实际会使用的家目录」（2026-10-12 真机定位的关键修复）。
# sshd 的 home 与 authorized_keys 查找路径都跟随注册表 ProfileList\<SID>\ProfileImagePath：
#   - 正常账号 → C:\Users\<user>；
#   - 目录被预建过的账号 → Windows 改用 C:\Users\<user>.<COMPUTERNAME> 注册（实测，
#     且可能被标记为临时 profile）。所以不能写死 C:\Users\<user>，必须按
#     ProfileImagePath 写 authorized_keys。
# 未注册 profile 时 sshd 行为不可靠，返回两个候选路径做兜底。
function Get-SshHomeDirs {
    param([string]$UserName)
    $real = Join-Path 'C:\Users' $UserName
    $sid  = $null
    try { $sid = (Get-LocalUser -Name $UserName -ErrorAction Stop).SID.Value } catch { }
    if ($sid) {
        $pip = (Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid" -ErrorAction SilentlyContinue).ProfileImagePath
        if ($pip) { return @($pip) }
    }
    return @((Join-Path 'C:\Users' "$UserName.$env:COMPUTERNAME"), $real)
}

# v6: 预建标准用户 profile。关键背景见 v6【7】：若先预建了 C:\Users\<user> 目录、
# 再让 Windows 去 profiling，Windows 会改注册 <user>.<COMPUTERNAME> 临时 profile，
# 导致 sshd 家目录漂移、公钥登录失败。所以必须「先建 profile，后写任何文件」。
# 已注册则直接返回；注册在非常规路径时给出告警（历史账号）。
$script:ProfileHelperSrc = @'
using System;
using System.Runtime.InteropServices;

public static class WinUserProfileNative
{
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool LogonUser(string user, string domain, string password, int logonType, int logonProvider, out IntPtr token);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct PROFILEINFO
    {
        public int dwSize;
        public int dwFlags;
        public string lpUserName;
        public string lpProfilePath;
        public string lpDefaultPath;
        public string lpServerName;
        public string lpPolicyPath;
        public IntPtr hProfile;
    }

    [DllImport("userenv.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool LoadUserProfile(IntPtr token, ref PROFILEINFO profileInfo);

    [DllImport("userenv.dll", SetLastError = true)]
    public static extern bool UnloadUserProfile(IntPtr token, IntPtr profile);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr handle);
}
'@

function Initialize-UserProfile {
    param([string]$UserName, [string]$PlainPassword)
    if (-not $UserName) { return $false }
    $sid = $null
    try { $sid = (Get-LocalUser -Name $UserName -ErrorAction Stop).SID.Value } catch { return $false }
    $regKey = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid"
    if (Test-Path -LiteralPath $regKey) {
        $pip = (Get-ItemProperty -LiteralPath $regKey -ErrorAction SilentlyContinue).ProfileImagePath
        if ($pip) {
            if ($pip -ne (Join-Path 'C:\Users' $UserName)) {
                Write-Warn "账号 $UserName 的 profile 注册在非常规路径: $pip（常见原因：目录曾被预建）。公钥将按该路径写入。"
            }
            Log "profile already registered for $UserName -> $pip"
            return $true
        }
    }
    if (-not $PlainPassword) { return $false }
    try {
        if (-not ('WinUserProfileNative' -as [type])) {
            Add-Type -TypeDefinition $script:ProfileHelperSrc -ErrorAction Stop
        }
        $hTok = [IntPtr]::Zero
        # 2 = LOGON32_LOGON_INTERACTIVE（本机账号默认有"允许本地登录"权限）
        if (-not [WinUserProfileNative]::LogonUser($UserName, '.', $PlainPassword, 2, 0, [ref]$hTok)) {
            Log "LogonUser($UserName) failed: win32err=$([Runtime.InteropServices.Marshal]::GetLastWin32Error())"
            return $false
        }
        try {
            $pi = [WinUserProfileNative+PROFILEINFO]::new()
            $pi.dwSize = [Runtime.InteropServices.Marshal]::SizeOf([type]'WinUserProfileNative+PROFILEINFO')
            $pi.dwFlags = 1   # PI_NOUI
            $pi.lpUserName = $UserName
            if ([WinUserProfileNative]::LoadUserProfile($hTok, [ref]$pi) -and $pi.hProfile -ne [IntPtr]::Zero) {
                [WinUserProfileNative]::UnloadUserProfile($hTok, $pi.hProfile) | Out-Null
                # v6: LoadUserProfile 可能"假成功"——若该 SID 存在残留的已加载 hive，
                # 它会直接复用、不写 ProfileList 注册（2026-10-12 实测），必须回读校验
                $pip = (Get-ItemProperty -LiteralPath $regKey -ErrorAction SilentlyContinue).ProfileImagePath
                Log "profile materialized for $UserName -> $pip"
                if (-not $pip) {
                    Write-Warn "账号 $UserName 的 profile 注册未落盘（疑似存在残留 hive/临时 profile，建议重启后重跑本脚本）"
                    return $false
                }
                return $true
            }
            Log "LoadUserProfile($UserName) failed: win32err=$([Runtime.InteropServices.Marshal]::GetLastWin32Error())"
            return $false
        } finally { [WinUserProfileNative]::CloseHandle($hTok) | Out-Null }
    } catch {
        Log "Initialize-UserProfile($UserName) exception: $($_.Exception.Message)"
        return $false
    }
}

# v6: 把「公钥写入某用户的 authorized_keys + 修 ACL」提取为函数。
# 原实现是内联的，且只覆盖当前用户：账号要到第 6 步才创建，第 4 步写密钥时
# $script:UserReady 还没赋值，于是 -CreateUser / -AddSshUser 场景下新账号的
# authorized_keys 永远写不上，第 9 步密钥登录自检必然失败。
# 返回：写成功的 authorized_keys 路径数组（失败为空数组）。
function Add-PublicKeyToUser {
    param([string]$UserName)
    if (-not $UserName) { return @() }
    $pub = Join-Path $script:SshDir 'id_ed25519.pub'
    if (-not (Test-Path -LiteralPath $pub)) { return @() }
    $pubLine = (Get-Content -LiteralPath $pub -Raw).Trim()
    if (-not $pubLine) { return @() }
    $written = @()
    foreach ($homeDir in @(Get-SshHomeDirs -UserName $UserName)) {
        $sshD     = Join-Path $homeDir '.ssh'
        $userKeys = Join-Path $sshD 'authorized_keys'
        try {
            # v6: 必须带 -ErrorAction Stop —— 全局 ErrorActionPreference=Continue 下，
            # 非终止错误会被静默吞掉、函数假报成功（实测踩到，误导排查）
            if (-not (Test-Path -LiteralPath $sshD)) { New-Item -ItemType Directory -Force -Path $sshD -ErrorAction Stop | Out-Null }
            $existing = if (Test-Path -LiteralPath $userKeys) { Get-Content -LiteralPath $userKeys -Raw } else { '' }
            if ($existing -notmatch [regex]::Escape($pubLine)) {
                Add-Content -LiteralPath $userKeys -Value $pubLine -Encoding ascii -ErrorAction Stop
            }
            # .ssh 目录与 authorized_keys 必须含 SYSTEM + Administrators 读权限（平台事实 2）
            Set-SshUserFileAcl -AccountName $UserName -SshDir $sshD -KeysFile $userKeys
            $written += $userKeys
        } catch {
            Log "Add-PublicKeyToUser($UserName) -> $sshD failed: $($_.Exception.Message)"
        }
    }
    if ($written.Count) { Log "Add-PublicKeyToUser($UserName) wrote: $($written -join '; ')" }
    return $written
}

# v6: 按 SID 解析管理员组名，避免系统组名本地化差异
function Get-AdminGroupName {
    try {
        $g = Get-LocalGroup -SID 'S-1-5-32-544' -ErrorAction Stop
        if ($g -and $g.Name) { return $g.Name }
    } catch { }
    return 'Administrators'
}

# v6: 幂等地确保用户属于管理员组；返回 'added' / 'already' / $null（失败）
function Add-UserToAdminGroup {
    param([string]$UserName)
    try {
        $member   = "$env:COMPUTERNAME\$UserName"
        $isMember = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue |
                      Where-Object { $_.Name -ieq $member -or $_.Name -ieq $UserName }).Count -gt 0
        if ($isMember) { return 'already' }
        Add-LocalGroupMember -Group (Get-AdminGroupName) -Member $UserName -ErrorAction Stop
        return 'added'
    } catch {
        Log "Add-UserToAdminGroup($UserName) failed: $($_.Exception.Message)"
        return $null
    }
}

function Show-Step {
    param([string]$Title, [string]$Hint = "", [string]$Expect = "")
    $script:StepNum++
    $script:StepTimer = [System.Diagnostics.Stopwatch]::StartNew()
    Write-Host ""
    Write-Host ("=" * 60) -ForegroundColor DarkGray
    Write-Host ("  步骤 {0}/{1}: {2}" -f $script:StepNum, $script:TotalSteps, $Title) -ForegroundColor Magenta
    if ($Expect) { Write-Host "    预计: $Expect" -ForegroundColor DarkGray }
    if ($Hint)   { Write-Host "    说明: $Hint" -ForegroundColor DarkGray }
}
function End-Step {
    if ($script:StepTimer) {
        $script:StepTimer.Stop()
        Write-Host ("    耗时: {0:N1} 秒" -f $script:StepTimer.Elapsed.TotalSeconds) -ForegroundColor DarkGray
        $script:StepTimer = $null
    }
}
function Show-Progress2 {
    param([string]$Activity, [string]$Status)
    if (-not $script:Interactive) { return }
    Write-Progress -Activity $Activity -Status $Status -PercentComplete -1
}
function Stop-Progress2 {
    param([string]$Activity = "任务")
    if (-not $script:Interactive) { return }
    Write-Progress -Activity $Activity -Status "完成" -Completed
}

# v3: 注册「重启后自动续跑」计划任务（登录时以最高权限运行）
# v7.1: 新增 -ExtraArgs，把本次显式参数原样透传给续跑（否则 -Port / -AddSshUser 等丢失）
function Register-AutoResume {
    param([string]$ScriptPath, [string]$ExtraArgs = "")
    $taskName = 'SetupSSH-AutoResume'
    try {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
        # 用 WindowsIdentity 取全限定名，对微软账号（MSA）比 $env:USERDOMAIN\$env:USERNAME 可靠
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        $arg = "-NoProfile -ExecutionPolicy Bypass -File `"$ScriptPath`" -ResumeAfterReboot"
        if ($ExtraArgs) { $arg += " $ExtraArgs" }
        $action    = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument $arg
        $trigger   = New-ScheduledTaskTrigger -AtLogOn -User $me
        $principal = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Highest
        $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                        -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings -Force | Out-Null
        Log "auto-resume task registered: $taskName (user=$me)"
        return $true
    } catch {
        Log "register auto-resume failed: $($_.Exception.Message)"
        return $false
    }
}


# ============================================================
# 配置 / 账号 / 服务 / 验证 —— v8 从主流程里提到这里
# ============================================================

# v8.1: 无损读写文本文件 —— 保留原文件编码（BOM 探测 → 严格 UTF-8 试解码 → 回退 ANSI）。
# 目的：脚本改写 sshd_config 时不能弄坏文件里既有的非 ASCII 内容，
# 也不能让 5.1（默认 ANSI）与 7（默认 UTF-8）因默认编码不同而产出不同字节。
function Get-TextFileEncoding {
    param([Parameter(Mandatory)][string]$Path)
    $b = [IO.File]::ReadAllBytes($Path)
    if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { return (New-Object Text.UTF8Encoding($true)) }
    if ($b.Length -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE) { return (New-Object Text.UnicodeEncoding($false, $true)) }
    if ($b.Length -ge 2 -and $b[0] -eq 0xFE -and $b[1] -eq 0xFF) { return (New-Object Text.UnicodeEncoding($true, $true)) }
    try {
        $strict = New-Object Text.UTF8Encoding($false, $true)
        $null = $strict.GetString($b)
        return (New-Object Text.UTF8Encoding($false))
    } catch { return [Text.Encoding]::Default }
}

# 设置 sshd 的监听端口。
# v8 修两处：
#   a) 原实现无条件备份+重写配置，导致每次重跑都多一份 .bak 且被迫重启服务；
#      现在内容没变就不写、不备份。
#   b) 原实现只在「Match 块行号 > 0」时插入 Port；若第一行就是 Match 块，
#      Port 会被追加到文件末尾 —— 那样它落在 Match 块内，成为条件指令而失效。
#      现在显式处理 index 0（插到文件最前面）。
# v8.1：读写都按文件自己的编码(Get-TextFileEncoding)，并不再把中文写进配置——
#   原实现 -Encoding ascii 把脚本自己写的中文注释全打成 '?'（生产机器上可见）。
# 返回 $true 表示配置真的被改动。
function Set-SshdPort {
    param([int]$Port, [string]$CfgPath)
    $dir = Split-Path $CfgPath
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }

    if (-not (Test-Path -LiteralPath $CfgPath)) {
        Write-Warn "未找到 sshd_config，创建标准默认配置"
        # 注释一律用 ASCII：sshd_config 是字节文件，任何编码转换都只会带来麻烦
        $tpl = @(
            "# OpenSSH Server config (created by setup-ssh.ps1)",
            "# Keep all comments ASCII-only: cmdlets rewrite non-ASCII as '?'.",
            "Port $Port",
            "",
            "PasswordAuthentication yes",
            "PubkeyAuthentication yes",
            "",
            "# Do NOT add a 'Match Group administrators' block: on Windows it makes the",
            "# auth child process crash (0xc0000005). See CHANGELOG platform fact 3.",
            "AuthorizedKeysFile .ssh/authorized_keys",
            "",
            "# authorized_keys and the .ssh directory must stay readable by SYSTEM and",
            "# Administrators, otherwise sshd reports 'Permission denied (publickey)'.",
            "",
            "Subsystem sftp sftp-server.exe"
        )
        [IO.File]::WriteAllText($CfgPath, (($tpl -join "`r`n") + "`r`n"), (New-Object Text.UTF8Encoding($false)))
        return $true
    }

    $enc   = Get-TextFileEncoding -Path $CfgPath
    $raw   = [IO.File]::ReadAllText($CfgPath, $enc)
    $nl    = if ($raw -match "`r`n") { "`r`n" } else { "`n" }
    $lines = @($raw -split "`r?`n")
    $new   = @($lines)
    $found = $false
    for ($i = 0; $i -lt $new.Count; $i++) {
        if ($new[$i] -match '^\s*Port\s+\d+') { $new[$i] = "Port $Port"; $found = $true }
    }
    if (-not $found) {
        $idx = -1
        for ($i = 0; $i -lt $new.Count; $i++) { if ($new[$i] -match '^\s*Match\s+') { $idx = $i; break } }
        if ($idx -eq 0)     { $new = @("Port $Port") + @($new) }
        elseif ($idx -gt 0) { $new = @($new[0..($idx-1)]) + "Port $Port" + @($new[$idx..($new.Count-1)]) }
        else                { $new += "Port $Port" }
    }
    $newText = $new -join $nl
    if ($newText -eq $raw) { return $false }

    Copy-Item -LiteralPath $CfgPath -Destination ("$CfgPath.bak-{0}" -f (Get-Date -Format yyyyMMdd-HHmmss)) -Force
    Remove-OldBackup -BasePath $CfgPath -Keep 3
    [IO.File]::WriteAllText($CfgPath, $newText, $enc)
    return $true
}

# SecureString -> 明文（用后立即 FreeBSTR，避免非托管内存泄漏）
function Get-PlainText {
    param([Security.SecureString]$Secure)
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try { return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [System.Runtime.InteropServices.Marshal]::FreeBSTR($bstr) }
}

function Get-RandomPassword {
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789!@#$%'
    -join (1..16 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] })
}

# 取得账号口令：显式传入 > 交互输入（两次确认）> 非交互随机生成
function Get-Password {
    param([string]$Provided)
    if ($Provided) { return $Provided }
    if ($script:Interactive) {
        Write-Host "请输入密码（不显示）:" -NoNewline
        $s1 = Read-Host -AsSecureString
        Write-Host "再次输入:" -NoNewline
        $s2 = Read-Host -AsSecureString
        $p1 = Get-PlainText $s1; $p2 = Get-PlainText $s2
        if (-not $p1 -or $p1 -ne $p2) { throw "密码为空或两次不一致" }
        return $p1
    }
    $rp = Get-RandomPassword
    $script:RandomPassword = $rp
    return $rp
}

# 列出可用于 SSH 登录的本地账号（启用状态 + 是否管理员）。
# v8: 原实现解析 `net user` 的多列文本、正则里找 Active/Passive 字样 —— 实测在真实输出上
#     0 命中（net user 无参数时只输出 3 列并排的用户名，没有状态列），整段一直是死代码，
#     从未打印过任何账号。改用 Get-LocalUser + 按 SID 取管理员组，快速且不受系统语言影响。
function Get-UsableAccounts {
    $admins = @()
    try {
        $admins = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop | ForEach-Object { $_.Name })
    } catch { }
    $skip = @('Administrator', 'Guest', 'DefaultAccount', 'WDAGUtilityAccount')
    $rows = @()
    foreach ($u in @(Get-LocalUser -ErrorAction SilentlyContinue | Sort-Object Name)) {
        if ($skip -contains $u.Name) { continue }
        $isAdmin = ($admins -contains $u.Name) -or ($admins -contains "$env:COMPUTERNAME\$($u.Name)")
        $rows += [pscustomobject]@{
            Name    = $u.Name
            Enabled = [bool]$u.Enabled
            IsAdmin = $isAdmin
            Line    = ("{0,-20} {1,-6} {2}" -f $u.Name,
                       $(if ($u.Enabled) { '已启用' } else { '已禁用' }),
                       $(if ($isAdmin) { '管理员' } else { '普通用户' }))
        }
    }
    return $rows
}

# 把 .ssh 目录与 authorized_keys 的 ACL 统一成「账号本人 + SYSTEM + Administrators」。
# 平台事实 2：缺 SYSTEM/Administrators 读权限时 sshd 读不到公钥。
# v8.1：
#   a) 授予对象改用 **SID** 而非名字 —— 名字解析一旦失败（域账号/机器改名/策略拦截），
#      icacls 会让你自己也被锁在 .ssh 外面（实测：DACL 留空 → 属主自己都读不了）；
#   b) 每条命令都看退出码 + 回读验收，失败就返回 $false 并报错，不再静默假成功；
#   c) 删掉 $AccountName 含 '\' 的死分支（按 SID 后不再需要）。
# 返回 $true 表示两个对象的 ACL 均已回读确认达标。
function Set-SshUserFileAcl {
    param(
        [Parameter(Mandatory)][string]$AccountName,
        [Parameter(Mandatory)][string]$SshDir,
        [string]$KeysFile = ''
    )
    $userSid = $null
    try { $userSid = (Get-LocalUser -Name $AccountName -ErrorAction Stop).SID.Value } catch { }
    if (-not $userSid) {
        try { $userSid = (New-Object Security.Principal.NTAccount("$env:COMPUTERNAME\$AccountName")).Translate([Security.Principal.SecurityIdentifier]).Value } catch { }
    }
    if (-not $userSid) {
        Write-Err "无法解析账号 $AccountName 的 SID，已跳过 ACL 设置（否则会把该账号锁在 .ssh 外面）"
        return $false
    }

    $ok = $true
    $targets = @(@{ Path = $SshDir; IsDir = $true })
    if ($KeysFile) { $targets += @{ Path = $KeysFile; IsDir = $false } }
    foreach ($t in $targets) {
        $path = $t.Path
        if (-not $path) { continue }
        if (-not (Test-Path -LiteralPath $path)) {
            if ($t.IsDir) { $ok = $false; Write-Err "ACL 目标目录不存在: $path" }
            continue
        }
        # v8.1: 精确重建 DACL（断继承且不保留副本，只留三条），再用回读验收
        $null = Set-AclExact -Path $path -SidList @($userSid, 'S-1-5-18', 'S-1-5-32-544') -IsDir:$t.IsDir

        # 回读验收：三条 Allow 必须都在，且不得留 Deny
        $need = @($userSid, 'S-1-5-18', 'S-1-5-32-544')
        $got = @{}
        $hasDeny = $false
        try {
            foreach ($ace in @((Get-Acl -LiteralPath $path).Access)) {
                if ($ace.AccessControlType -ne 'Allow') { $hasDeny = $true; continue }
                $sid = $null
                try { $sid = $ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { $hasDeny = $true; continue }
                $got[$sid] = $true
            }
        } catch { $hasDeny = $true }
        $missing = @($need | Where-Object { -not $got[$_] })
        if ($hasDeny -or $missing.Count) {
            $ok = $false
            Write-Err "ACL 未生效: $path（缺少: $($missing -join ',')；存在 Deny/异常: $hasDeny）"
            Write-Host "    sshd 将无法读取该路径下的 authorized_keys（密钥登录会报 Permission denied）" -ForegroundColor DarkYellow
        }
    }
    return $ok
}

# 直接建 TCP 连接判断端口是否可达。
# v8: 取代 Test-NetConnection —— 后者要先加载 NetTCPIP 模块，实测单次 1.2-2.0 秒；
#     TcpClient 直连是毫秒级，且不依赖该模块（Server Core / 精简镜像上可能没有）。
function Test-TcpPort {
    param([string]$Target = '127.0.0.1', [int]$Port = 22, [int]$TimeoutMs = 1500)
    $c = New-Object System.Net.Sockets.TcpClient
    $iar = $null
    try {
        $iar = $c.BeginConnect($Target, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
        try { $c.EndConnect($iar) } catch { return $false }
        return $true
    } catch { return $false }
    finally {
        # v8.1: 超时路径也必须释放 —— 原来 30 次超时会稳定泄漏 30 个等待句柄（实测）
        try { if ($iar) { $iar.AsyncWaitHandle.Close() } } catch { }
        try { $c.Close() } catch { }
    }
}

# 注册 sshd 服务。原实现同一段 sc create 在 3 处重复（离线负载 / GitHub 路径 / 第 6 步），
# 这里合并。路径含空格时走 cmd 静态串 —— pwsh7 会把内嵌引号转义成字面 \" 传给 sc.exe，
# 只有 cmd 分支能稳定保住引号（串内无用户输入，无注入面）。
# ============================================================
# v8.4: 回补 v7.7 的判定/解读能力（本地 v8.3 丢失；2026-12-17 Win11 部署日志暴露）
#   Format-Win32Code / Get-ErrorHint  —— 错误码 -> 十六进制 + 原因/下一步
#   Test-FirewallPortInFilter         —— 端口过滤器匹配（'{22}' / '20-25' / 'Any'）
#   Test-FirewallRuleUnrestricted     —— 放行规则是否被 Program/远端地址/服务/接口/认证 限定
#   Get-BlockingFirewallRule          —— ActiveStore（含 GPO 下发）里覆盖同端口的 Block 规则
# ============================================================
function Format-Win32Code {
    param([int]$Code)
    return ('0x{0:X8}' -f ([uint32]([int64]$Code -band 4294967295L)))
}

function Get-ErrorHint {
    param([string]$Text)
    if (-not $Text) { return '' }
    $map = @(
        @{ P = '0x80240438|0x80072EE7|\b11001\b|NAME_NOT_RESOLVED|未能解析此远程名称'; H = 'DNS 解析失败/无外网（Windows Update、DISM 与 GitHub 都会失败）' },
        @{ P = '0x8024402C|0x80244018|0x80072EE2|forbidden|HTTP 403'; H = '代理或防火墙拦截了 Windows Update（HTTP 403 / 超时）' },
        @{ P = '0x800F0954'; H = 'WSUS/GPO 指定了更新源，禁止回退到 Windows Update' },
        @{ P = '0x800F081F|0x800F0906'; H = '没有可用的组件源（离线或源版本不匹配）' },
        @{ P = '0x8A15000F|1978335217'; H = 'winget 源索引不可用（离线/源未初始化）' }
    )
    foreach ($m in $map) { if ($Text -match $m.P) { return $m.H } }
    return ''
}

function Test-FirewallPortInFilter {
    param($LocalPort, [int]$Port)
    foreach ($rawPort in @($LocalPort)) {
        $s = ([string]$rawPort).Trim().Trim('{', '}', '"')
        foreach ($tok in ($s -split ',')) {
            $tk = $tok.Trim()
            if ($tk -eq 'Any') { return $true }
            if ($tk -match '^(\d+)$' -and [int]$Matches[1] -eq $Port) { return $true }
            if ($tk -match '^(\d+)\s*-\s*(\d+)$' -and $Port -ge [int]$Matches[1] -and $Port -le [int]$Matches[2]) { return $true }
        }
    }
    return $false
}

function Test-FirewallRuleUnrestricted {
    param($Rule, [string]$SshdExe)
    $app = $Rule | Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue
    if ($app -and $app.Program -and $app.Program -ne 'Any') {
        $p = [Environment]::ExpandEnvironmentVariables([string]$app.Program)
        if (-not $SshdExe -or ($p.Trim() -ne $SshdExe.Trim())) { return $false }
    }
    $svc = $Rule | Get-NetFirewallServiceFilter -ErrorAction SilentlyContinue
    if ($svc -and $svc.Service -and $svc.Service -ne 'Any' -and $svc.Service -ne 'sshd') { return $false }
    $it = $Rule | Get-NetFirewallInterfaceTypeFilter -ErrorAction SilentlyContinue
    if ($it -and $it.InterfaceType -and $it.InterfaceType -ne 'Any') { return $false }
    $af = $Rule | Get-NetFirewallAddressFilter -ErrorAction SilentlyContinue
    if ($af) {
        if ($af.LocalAddress  -and -not (@($af.LocalAddress)  -contains 'Any')) { return $false }
        if ($af.RemoteAddress -and -not (@($af.RemoteAddress) -contains 'Any')) { return $false }
    }
    $sf = $Rule | Get-NetFirewallSecurityFilter -ErrorAction SilentlyContinue
    if ($sf -and $sf.Authentication -and $sf.Authentication -notin @('NotRequired', 'Any')) { return $false }
    return $true
}

function Get-BlockingFirewallRule {
    param([int]$Port)
    # 只看本机持久存储会漏掉 GPO 下发的 Block，必须查 ActiveStore
    return @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -Action Block -Enabled True -ErrorAction SilentlyContinue |
             ForEach-Object {
                 $r = $_
                 $pf = $r | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue
                 if ($pf -and @('TCP', 'Any') -contains $pf.Protocol -and (Test-FirewallPortInFilter -LocalPort $pf.LocalPort -Port $Port)) { $r }
             })
}

function Register-SshdService {
    param([Parameter(Mandatory)][string]$SshdExe)
    if (Get-Service -Name sshd -ErrorAction SilentlyContinue) { return $true }
    if ($SshdExe -match '\s') {
        & cmd.exe /c ('sc.exe create sshd binPath= "' + $SshdExe + '" start= auto DisplayName= "OpenSSH SSH Server"') 2>&1 | Out-Null
    } else {
        & sc.exe create sshd binPath= $SshdExe start= auto DisplayName= 'OpenSSH SSH Server' obj= LocalSystem 2>&1 | Out-Null
    }
    Log "sc create sshd exit=$LASTEXITCODE"
    return [bool](Get-Service -Name sshd -ErrorAction SilentlyContinue)
}

# 打印本机所有主机密钥的指纹（方便客户端核对 known_hosts）。
# v8: 原来写死只查 ssh_host_ed25519_key，密钥集不含 ed25519 时什么也不显示。
function Get-HostKeyFingerprints {
    $dir = Join-Path $env:ProgramData 'ssh'
    $kg  = Get-SshKeygenPath
    $out = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter 'ssh_host_*_key.pub' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
        # try/catch 必不可少：Windows PowerShell 5.1 会把原生 stderr 包装成
        # ErrorRecord，调用方 EAP=Stop 时会直接抛异常。
        try {
            $o = ((& $kg -lf $f.FullName 2>&1 | ForEach-Object { "$_" }) -join ' ').Trim()
        } catch { $o = '' }
        # 只接受真正的指纹行（"<bits> <fingerprint> <comment> (<type>)"）。
        # 非提权运行时 ssh-keygen 会报 "Permission denied"（主机密钥 ACL 只给 SYSTEM+
        # Administrators，这是期望状态）—— 报错文本绝不能当指纹打印出去。
        if ($LASTEXITCODE -eq 0 -and $o -match '^\d+\s+\S+') { $out += $o }
    }
    return $out
}

#endregion ===== 函数 =====

#region ===== 主流程 =====

if ($Help) { Get-Help $PSCommandPath -Detailed; exit 0 }

if ($Port -lt 1 -or $Port -gt 65535) { Write-Err "无效端口: $Port"; exit 2 }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

# v3: 重启后续跑模式 —— 先无条件清理计划任务（必须在权限判断之前，避免残留任务）
$script:IsResumeRun = [bool]$ResumeAfterReboot
if ($script:IsResumeRun) {
    Write-Host ""
    Write-Host "==============================================" -ForegroundColor Cyan
    Write-Host "  重启后自动续跑模式（ResumeAfterReboot）" -ForegroundColor Cyan
    Write-Host "==============================================" -ForegroundColor Cyan
    try {
        Unregister-ScheduledTask -TaskName 'SetupSSH-AutoResume' -Confirm:$false -ErrorAction SilentlyContinue
        Log "auto-resume task removed"
    } catch { }
    # 给系统服务与文件落地留出初始化时间
    Start-Sleep -Seconds 8
    if (-not $isAdmin) {
        Write-Warn "续跑任务未获得管理员权限，后续步骤可能失败。请手动以管理员身份重新运行。"
    }
}

# 客户端步骤不需要管理员；服务端安装与卸载（-Uninstall）需要
# v7.1: -ClientOnly 不再放行 -Uninstall（卸载必须管理员）
if (-not $isAdmin -and -not $Preflight -and ($Uninstall -or -not $ClientOnly)) {
    Write-Err "服务端安装需要管理员权限。"
    Write-Err "请右键 setup-ssh.bat -> 以管理员身份运行，或执行："
    Write-Host ('  Start-Process powershell -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File ""{0}"""' -f $PSCommandPath) -ForegroundColor DarkGray
    exit 1
}

$script:Interactive    = $Host.Name -eq 'ConsoleHost' -and -not [Console]::IsInputRedirected
$script:RandomPassword = ""
$script:AdminReady     = $false
$script:UserReady      = ""
$script:SshDir         = Join-Path $env:USERPROFILE '.ssh'
$script:CfgPath        = Join-Path $env:ProgramData 'ssh\sshd_config'
$script:NeedsRebootForStaged = $false
$script:VerifyFailed   = $false    # v8.1: 第 8 步自检失败时置位 -> 退出码非 0，不再一味 exit 0

# v7.1: 记录本次显式传入的参数，供 -RebootNow 注册的续跑任务原样透传
# （原实现只带 -ResumeAfterReboot，-Port / -AddSshUser 等在重启后全部丢失）
$__fwd = @()
$__fwdLog = @()
foreach ($__k in @($PSBoundParameters.Keys)) {
    if ($__k -in @('RebootNow', 'ResumeAfterReboot', 'Help')) { continue }
    $__v = $PSBoundParameters[$__k]
    if ($__v -is [switch]) {
        if ($__v.IsPresent) { $__fwd += "-$__k"; $__fwdLog += "-$__k" }
    } elseif ($__v -is [int]) {
        $__fwd += "-$__k $__v"; $__fwdLog += "-$__k $__v"
    } elseif ($__v -is [string] -and $__v) {
        $__s = $__v
        # 值尾部若是反斜杠，会把闭合引号吃掉（-PackagePath "D:\pkg\" → 收到 D:\pkg"），先补一个
        if ($__s -match '\\$') { $__s = $__s + '\' }
        $__fwd += "-$__k `"$($__s -replace '"', '\"')`""
        # v8.1: 日志脱敏 —— 口令绝不落盘（续跑任务仍用真实值，那部分在 $__fwd 里）
        if ($__k -match 'Password$') { $__fwdLog += "-$__k <已隐去>" }
        elseif ($__k -eq 'CreateUser' -and $__v -match ':') { $__fwdLog += "-$__k `"$($__v.Split(':')[0]):<已隐去>`"" }
        else { $__fwdLog += "-$__k `"$__v`"" }
    }
}
$script:ForwardArgs = ($__fwd -join ' ')
Log "forward args for reboot-resume: [$($__fwdLog -join ' ')]"

Log "===== setup-ssh v8.4 start (admin=$isAdmin clientOnly=$ClientOnly resume=$script:IsResumeRun addSshUser=$AddSshUser preferOffline=$PreferOffline) ====="

# ============================================================
# 步骤 1/8: 环境预检
# ============================================================
Show-Step -Title "环境预检" -Expect "几秒" -Hint "系统版本 / 功能状态 / 待重启标记 / sshd 服务"

$os = Get-CimInstance Win32_OperatingSystem
Log "OS: $($os.Caption) build $($os.BuildNumber)"
Write-Host ("    系统: {0} build {1} ({2})" -f $os.Caption, $os.BuildNumber, $os.OSArchitecture)
Write-Host ("    管理员权限: {0}" -f $isAdmin)

# v2 新增：待重启检测 —— 这是 Add-WindowsCapability 失败的常见根因
$script:RebootPending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
                        (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
if ($script:RebootPending) {
    Write-Warn "检测到系统待重启（RebootPending）"
    Write-Host "       这会导致 Add-WindowsCapability 失败（0x800f0954 / 0x800f081f）。" -ForegroundColor DarkYellow
    Write-Host "       建议：先重启系统，再重新运行本脚本。脚本仍会尝试其它降级路径。" -ForegroundColor DarkYellow
    Log "RebootPending = TRUE"
} else {
    Write-Host "    待重启标记: 无"
}

# v5: 用解析出的实际路径；解析不到时退回 System32 作为「安装目标」默认值
# v6: 只解析一次（原来连调两次 Get-SshdExePath，多余）
$sshdExe = Get-SshdExePath
$sshdFound = [bool]$sshdExe
if (-not $sshdExe) { $sshdExe = Join-Path $env:WINDIR 'System32\OpenSSH\sshd.exe' }
Write-Host ("    sshd.exe: {0}" -f $(if ($sshdFound) { "已存在 -> $sshdExe" } else { '缺失' }))
$svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
if ($svc) { Write-Host ("    sshd 服务: {0} / {1}" -f $svc.Status, $svc.StartType) } else { Write-Host "    sshd 服务: 未安装" }
End-Step

# ============================================================
# 预检/卸载模式（仅 -Preflight / -Uninstall；运行时显示为步骤 2/2）
# ============================================================
if ($Preflight -or $Uninstall) {
    Show-Step -Title $(if ($Preflight) { "预检模式（只读）" } else { "卸载 OpenSSH Server" })

    if ($Preflight) {
        try {
            $c = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' -ErrorAction Stop
            if (@($c).Count -gt 0) { $c | Select-Object Name, State | Format-Table -AutoSize | Out-String | Write-Host }
            else { Write-Warn "未查询到 OpenSSH.Server 功能（组件库可能不完整）" }
        } catch { Write-Warn "读取功能状态失败: $($_.Exception.Message)" }

        $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
        Write-Host ("sshd 服务: " + $(if ($svc) { "$($svc.Status) / $($svc.StartType)" } else { '未安装' }))
        $resolved = Get-SshdExePath
        Write-Host ("sshd.exe : " + $(if ($resolved) { "存在 -> $resolved" } else { '缺失' }))
        $svcReg = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\sshd' -ErrorAction SilentlyContinue
        if ($svcReg) { Write-Host ("服务 ImagePath: " + $svcReg.ImagePath) }
        Write-Host ("sshd_config: " + $(if (Test-Path $script:CfgPath) { '存在' } else { '缺失' }))
        $sshCli = Get-Command ssh.exe -ErrorAction SilentlyContinue
        Write-Host ("客户端 ssh: " + $(if ($sshCli) { $sshCli.Source } else { '缺失' }))
        Write-Host ("用户密钥目录: " + $(if (Test-Path $script:SshDir) { '存在' } else { '缺失' }))
        Write-Host "预检完成（只读，未做任何修改）"
    } else {
        if ($svc) {
            try {
                Stop-Service sshd -Force -ErrorAction SilentlyContinue
                Set-Service sshd -StartupType Disabled -ErrorAction SilentlyContinue
                & sc.exe delete sshd 2>&1 | Out-Null
                # v7.1: 复核删除结果，不再无条件打印成功
                Start-Sleep -Milliseconds 300
                if (Get-Service sshd -ErrorAction SilentlyContinue) {
                    Write-Warn "sshd 服务仍未删除（权限不足或需重启后清理）"
                } else {
                    Write-Ok "sshd 服务已停止并删除"
                }
            } catch { Write-Warn "删除服务时出现问题: $($_.Exception.Message)" }
        } else { Write-Host "sshd 服务不存在，跳过" }

        foreach ($f in @((Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'))) {
            if (Test-Path $f) { Remove-Item $f -Force; Write-Ok "已删除 $f" }
        }
        Write-Warn "未删除 C:\ProgramData\ssh 下的主机密钥与配置（便于重装复用）。"
        Write-Warn "如需彻底清除 OpenSSH 功能："
        Write-Host "  Remove-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0" -ForegroundColor DarkGray
    }
    End-Step
    Write-Host ""
    Write-Host "日志: $script:LogPath" -ForegroundColor DarkGray
    exit 0
}

# ============================================================
# 步骤 2/8: 安装 OpenSSH Server（五级降级链）
# ============================================================
if ($ClientOnly) {
    Show-Step -Title "客户端模式：跳过服务端安装" -Expect "0 秒"
    Write-Host "    -ClientOnly 已指定，仅进行客户端配置"
    End-Step
} else {
    Show-Step -Title "安装 OpenSSH Server" -Expect "1-5 分钟" -Hint "降级链: Add-WindowsCapability -> DISM -> 本地离线包 -> winget -> GitHub"

    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' -ErrorAction SilentlyContinue |
           Where-Object { $_.Name -like 'OpenSSH.Server*' } | Select-Object -First 1
    if ($cap) { Write-Host "    功能状态: $($cap.State)" } else { Write-Host "    功能状态: 未查询到" }

    $capState = if ($cap) { $cap.State } else { 'NotFound' }
    # v5 关键修复：以「磁盘上是否真有可用的 sshd.exe」为准，而不是以 capability 状态为准。
    # 本机实例：sshd 装在 Program Files 且服务正常运行，但 capability 因 CBS 卡死
    # 永远停留在 InstallPending —— 旧逻辑会据此误报「需要重启」并拒绝继续。
    $onDisk = Get-SshdExePath
    $installed = [bool]$onDisk
    if ($installed) { $sshdExe = $onDisk }
    $installMode = ""
    Log "install begin: capState=$capState sshdOnDisk=$onDisk rebootPending=$($script:RebootPending)"

    # v7: -PreferOffline —— 全新/无网环境优先用本地离线负载（成功则跳过全部联网路径）
    # v7.1: 若组件已暂存待重启（InstallPending），优先走重启落地，不抢装
    if ($PreferOffline -and -not $installed -and $capState -ne 'InstallPending') {
        $payload = Resolve-OfflinePayload -ExplicitPath $PackagePath
        if ($payload) {
            Write-Host "    -PreferOffline：使用本地离线负载 $payload"
            $pExe = Install-FromPayload -PayloadDir $payload -TrustPayload:([bool]$PackagePath)
            if ($pExe) {
                $sshdExe = $pExe; $installed = $true; $installMode = "本地离线包"
                Write-Ok "安装成功（本地离线包）-> $pExe"
            } else {
                Write-Err "本地离线负载安装失败（原因见上）。-PreferOffline 仍将尝试联网链路，但无网机器到这里就装不上了。"
                Write-Host "    常见原因: 包内 sshd.exe 无 Microsoft 签名（被安全闸门拒收）/ 文件损坏 / 版本不匹配。" -ForegroundColor DarkYellow
                Write-Host "    处置: 若确认包来源可信，用 -PackagePath 显式指定（=人工确认，跳过签名校验）：" -ForegroundColor DarkYellow
                Write-Host "        setup-ssh.bat -PreferOffline -PackagePath `"<zip 或含 sshd.exe 的目录>`"" -ForegroundColor White
                Write-Host "    或在任一已装好 OpenSSH Server 的机器上以管理员运行 OpenSSH-Offline-Bundle\Build-Bundle.ps1 重新采集负载。" -ForegroundColor DarkYellow
            }
        } else {
            Write-Err "-PreferOffline 已指定，但没找到可用的本地离线负载（脚本目录需含 OpenSSH-Offline-Bundle.zip 或 payload 目录）"
            if ($script:PayloadRejects.Count) {
                Write-Host "    已找到候选，但全部不可用：" -ForegroundColor DarkYellow
                foreach ($r in $script:PayloadRejects) { Write-Host ("      - " + $r) -ForegroundColor DarkYellow }
                Write-Host "    处置 A: 用可信包显式指定（=人工确认，跳过签名校验）:" -ForegroundColor DarkYellow
                Write-Host "        setup-ssh.bat -PreferOffline -PackagePath `"<zip 或含 sshd.exe 的目录>`"" -ForegroundColor White
                Write-Host "    处置 B: 在任一已装好 OpenSSH Server 的机器上以管理员重采集负载" -ForegroundColor DarkYellow
                Write-Host "        （v8.3 起 Build-Bundle.ps1 打包前自校验签名，未签名直接拒绝打包）:" -ForegroundColor DarkYellow
                Write-Host "        OpenSSH-Offline-Bundle\Build-Bundle.ps1" -ForegroundColor White
            } else {
                Write-Host "    目录里没有 OpenSSH-Offline-Bundle.zip / payload 目录。" -ForegroundColor DarkYellow
            }
            Write-Host "    回退常规链路（Windows Update / DISM / winget / GitHub）..." -ForegroundColor DarkYellow
        }
    }

    if ($installed) {
        Write-Ok "OpenSSH Server 已安装：$sshdExe"
        $svcChk = Get-Service sshd -ErrorAction SilentlyContinue
        if ($svcChk) { Write-Host ("    服务: {0} / {1}" -f $svcChk.Status, $svcChk.StartType) -ForegroundColor DarkGray }
        if ($capState -eq 'InstallPending') {
            Write-Host "    注：capability 状态仍为 InstallPending（本机 CBS 卡死所致），已忽略。" -ForegroundColor DarkGray
        }
    } elseif ($capState -eq 'InstallPending') {
        # v3 修复：InstallPending = 组件已下载并暂存，只差一次重启落地，不是失败
        Write-Warn "检测到组件已下载并暂存（InstallPending）—— 安装其实已完成，只差一次重启"
        Write-Host "    重启后 sshd.exe 会自动出现在 $sshdExe" -ForegroundColor DarkYellow
        $script:NeedsRebootForStaged = $true
    } else {

        # --- 降级 1: Add-WindowsCapability ---
        if ($script:RebootPending) {
            Write-Warn "跳过 Add-WindowsCapability（存在待重启标记，大概率失败）"
        } else {
            try {
                Show-Progress2 -Activity "安装 OpenSSH Server" -Status "从 Windows Update 获取组件 ..."
                if ($cap) { $cap | Add-WindowsCapability -Online -ErrorAction Stop | Out-Null }
                else { Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' -ErrorAction Stop | Out-Null }
                Stop-Progress2 -Activity "安装 OpenSSH Server"
                $installed = (Test-Path $sshdExe)
                if ($installed) { $installMode = "Add-WindowsCapability"; Write-Ok "安装成功（Add-WindowsCapability）" }
            } catch {
                Stop-Progress2 -Activity "安装 OpenSSH Server"
                # v8.4: 错误码解读（回补 v7.7 的 Get-ErrorHint）
                $capMsg = "Add-WindowsCapability 失败: $($_.Exception.Message)"
                $capHint = Get-ErrorHint -Text $capMsg
                if ($capHint) { Write-Warn ($capMsg + " -> " + $capHint) } else { Write-Warn $capMsg }
                Log "Add-WindowsCapability failed: $($_.Exception.Message)"
            }
        }

        # --- 降级 2: DISM ---
        if (-not $installed) {
            try {
                Write-Host "    尝试 DISM /Add-Capability ..."
                $d = & dism.exe /Online /Add-Capability /CapabilityName:OpenSSH.Server~~~~0.0.1.0 2>&1
                $code = $LASTEXITCODE
                Log "dism exit=$code : $(($d | Out-String) -replace "`r?`n", ' | ')"
                if ($code -eq 0 -or $code -eq 3010) {
                    $installed = (Test-Path $sshdExe)
                    if ($installed) { $installMode = "DISM"; Write-Ok "安装成功（DISM）" }
                    else {
                        # v3 修复：DISM 返回 0 但文件未落地 = 已暂存，等重启
                        Log "dism reported success but sshd.exe absent -> treating as staged-pending-reboot"
                        Write-Warn "DISM 报告成功，但文件需重启后才落地（暂存完成）"
                        $script:NeedsRebootForStaged = $true
                    }
                } else {
                    # v8.4: 十进制码没人看得懂 -> 附十六进制与解读（回补 Format-Win32Code / Get-ErrorHint）
                    $dismHex  = Format-Win32Code -Code $code
                    $dismHint = Get-ErrorHint -Text ((($d | Out-String) + " " + $dismHex))
                    if (-not $dismHint) { $dismHint = "错误码未收录 -> 看 C:\Windows\Logs\DISM\dism.log 与 C:\Windows\Logs\CBS\CBS.log" }
                    Write-Warn "DISM 返回 $code ($dismHex) -> $dismHint"
                }
            } catch { Write-Warn "DISM 调用异常: $($_.Exception.Message)" }
        }

        # --- 降级 2.5 (v7): 本地离线负载 ---
        # 全新系统常无外网（或被墙）：WU/DISM 与 winget/GitHub 全链路都会失败，
        # 脚本目录带离线包（OpenSSH-Offline-Bundle.zip / payload 目录）时在此离线完成安装。
        if (-not $installed -and -not $script:NeedsRebootForStaged) {
            $payload = Resolve-OfflinePayload -ExplicitPath $PackagePath
            if ($payload) {
                Write-Host "    尝试本地离线负载安装（$payload）..."
                $pExe = Install-FromPayload -PayloadDir $payload -TrustPayload:([bool]$PackagePath)
                if ($pExe) {
                    $sshdExe = $pExe; $installed = $true; $installMode = "本地离线包"
                    Write-Ok "安装成功（本地离线包）-> $pExe"
                } else {
                    Write-Warn "本地离线负载安装未成功（继续后续降级）"
                }
            }
        }

        # --- 降级 3: winget ---
        if (-not $installed -and -not $script:NeedsRebootForStaged -and (Get-Command winget.exe -ErrorAction SilentlyContinue)) {
            # v3 修复：真实包 ID 是 Microsoft.OpenSSH.Preview（旧代码写的 .Beta 不存在）
            foreach ($pkgId in @('Microsoft.OpenSSH.Preview', 'Microsoft.OpenSSH.Beta')) {
                if ($installed) { break }
                try {
                    Write-Host "    尝试 winget install $pkgId ..."
                    $w = & winget.exe install --id $pkgId --source winget `
                            --accept-source-agreements --accept-package-agreements --silent --disable-interactivity 2>&1
                    $wcode = $LASTEXITCODE
                    Log "winget $pkgId exit=$wcode : $(($w | Out-String) -replace "`r?`n", ' | ')"
                    # v5 修复：winget 装到 Program Files\OpenSSH，不能用 System32 的路径判断成败
                    $afterW = Get-SshdExePath
                    if ($wcode -eq 0 -and $afterW) {
                        $sshdExe = $afterW
                        $installMode = "winget"; $installed = $true; Write-Ok "安装成功（winget: $pkgId）-> $afterW"
                    } else {
                        # v8.4: 附十六进制与解读
                        $wHex  = Format-Win32Code -Code ([int]$wcode)
                        $wHint = Get-ErrorHint -Text ((($w | Out-String) + " " + $wHex))
                        if ($wHint) { Write-Warn "winget $pkgId 未成功（exit=$wcode / $wHex）-> $wHint" } else { Write-Warn "winget $pkgId 未成功（exit=$wcode / $wHex）" }
                    }
                } catch { Write-Warn "winget 调用异常: $($_.Exception.Message)" }
            }
        }

        # --- 降级 4: GitHub 离线包 ---
        if (-not $installed -and -not $script:NeedsRebootForStaged) {
            try {
                Write-Host "    尝试 GitHub 官方离线包（Win32-OpenSSH-Portable）..."
                # v3 修复：原代码 tag 'V_9_5_p2_Labs' 是错的（404）。
                # 改为动态查询最新 release，失败时回退到已知有效 tag。
                $ver  = $null
                $asset = 'OpenSSH-Win64.zip'
                try {
                    $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/PowerShell/Win32-OpenSSH/releases/latest' `
                              -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
                    if ($rel.tag_name) { $ver = $rel.tag_name }
                } catch { Log "github api failed: $($_.Exception.Message)" }
                if (-not $ver) { $ver = '10.0.0.0p2-Preview'; Write-Host "    API 不可用，回退到 tag $ver" }
                Log "github tag resolved: $ver"

                $url = "https://github.com/PowerShell/Win32-OpenSSH/releases/download/$ver/$asset"
                $zip = Join-Path $env:TEMP $asset
                # v5: 装到 Program Files\OpenSSH，与 winget / 官方约定一致
                $dst = 'C:\Program Files\OpenSSH'
                Write-Host "    下载 $url"
                Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -TimeoutSec 180 -ErrorAction Stop
                Log "downloaded $((Get-Item $zip).Length) bytes"
                # v7: 解到唯一目录 —— 原实现扫 TEMP 里所有 OpenSSH-Win64*，可能命中历史残留
                $ex = Join-Path $env:TEMP ('openssh-dl-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
                Expand-Archive -LiteralPath $zip -DestinationPath $ex -Force -ErrorAction Stop
                $inner = Get-ChildItem $ex -Directory -Filter 'OpenSSH-Win64*' -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($inner) {
                    if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
                    Move-Item $inner.FullName $dst -Force
                    # v3: 优先用官方 install-sshd.ps1 注册服务（它会正确设置权限与 StartType）
                    $setupScript = Join-Path $dst 'install-sshd.ps1'
                    if (Test-Path $setupScript) {
                        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setupScript 2>&1 | Out-Null
                        Log "ran install-sshd.ps1 (exit=$LASTEXITCODE)"
                    } else {
                        $null = Register-SshdService -SshdExe (Join-Path $dst 'sshd.exe')
                    }
                    # v5 修复：同样不能再拿 System32 的路径判断成败
                    $afterDl = Get-SshdExePath
                    if ($afterDl) {
                        $sshdExe = $afterDl
                        $installed = $true
                        $installMode = "GitHub离线包"
                        Write-Ok "安装成功（离线包 + 官方 install-sshd.ps1）-> $afterDl"
                    }
                }
            } catch { Write-Warn "离线包安装失败: $($_.Exception.Message)" }
        }
    }

    # v3: 暂存待重启的情形单独处理 —— 引导重启并注册自动续跑
    if ($script:NeedsRebootForStaged -and -not (Test-Path $sshdExe)) {
        Write-Host ""
        Write-Warn "==> 组件已就绪，需要重启系统才能完成落地"
        Write-Host "    重启后 sshd.exe 会自动出现，本脚本会自动继续完成剩余配置。" -ForegroundColor DarkYellow
        if ($script:IsResumeRun) {
            # 防死循环：续跑过一轮后仍处于 InstallPending，不再自动重启
            Write-Warn "续跑后仍为 InstallPending，已停止自动重启以免循环。"
            Write-Host "    请手动检查：Get-WindowsCapability -Online -Name OpenSSH.Server*" -ForegroundColor DarkYellow
            Write-Host "    日志: $script:LogPath" -ForegroundColor DarkGray
            End-Step
            exit 4
        }
        if ($RebootNow) {
            if (Register-AutoResume -ScriptPath $PSCommandPath -ExtraArgs $script:ForwardArgs) {
                Write-Ok "已注册自动续跑任务（登录后以最高权限运行）"
                Write-Host ""
                Write-Host "    即将重启系统以完成 OpenSSH 组件落地。" -ForegroundColor Yellow
                Write-Host "    请先保存其它程序中的未保存工作！按 Ctrl+C 可取消。" -ForegroundColor Yellow
                Write-Host ""
                for ($s = 30; $s -gt 0; $s--) {
                    Write-Host ("`r    倒计时 {0,2} 秒 ...  " -f $s) -NoNewline -ForegroundColor Yellow
                    Start-Sleep -Seconds 1
                }
                Write-Host ""
                Log "RebootNow: restarting after countdown"
                End-Step
                Restart-Computer -Force
                exit 4
            } else {
                Write-Warn "自动续跑注册失败，请手动重启后重新运行脚本"
            }
        } else {
            Write-Host "    请重启后重新运行本脚本；或加 -RebootNow 自动重启并续跑：" -ForegroundColor DarkYellow
            Write-Host "        setup-ssh.bat -RebootNow" -ForegroundColor White
        }
        Write-Host "日志: $script:LogPath" -ForegroundColor DarkGray
        End-Step
        exit 4
    }

    if (-not (Test-Path $sshdExe)) {
        Write-Err "OpenSSH Server 安装失败，所有降级路径均未成功。"
        Write-Err "建议按顺序排查："
        Write-Host "  1. 重启系统后重试（当前 RebootPending=$($script:RebootPending)）" -ForegroundColor DarkGray
        Write-Host "  2. 手动: Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0" -ForegroundColor DarkGray
        Write-Host "  3. 检查 Windows Update 服务与代理设置" -ForegroundColor DarkGray
        Write-Host "  4. 控制面板 -> 程序 -> 启用或关闭 Windows 功能 -> 勾选 OpenSSH 服务器" -ForegroundColor DarkGray
        Write-Host "日志: $script:LogPath" -ForegroundColor DarkGray
        End-Step; exit 1
    }
    Write-Ok ("sshd.exe 就位" + $(if ($installMode) { "（来源: $installMode）" } else { "" }))
    End-Step

    # ========================================================
    # 步骤 3/8: 生成主机密钥 + 配置 sshd_config
    # ========================================================
    Show-Step -Title "配置 sshd（主机密钥 + sshd_config）" -Expect "几秒" -Hint "校验前补齐主机密钥；配置正确且已备份"

    if (Set-SshdPort -Port $Port -CfgPath $script:CfgPath) {
        Write-Ok "sshd 监听端口已设为 $Port（原配置已备份）"
    } else {
        Write-Ok "sshd 监听端口已是 $Port（配置未变更，未重写）"
    }

    # v6.1: 全新安装死锁修复 —— 见文件头 v6 修复【9】。
    # sshd -t 校验要求主机密钥已存在；密钥本在服务首次启动时才自动生成，
    # 不先补齐则「全新机器首次运行」必然卡在下方校验处退出。
    # v7: 改走 New-EmptyPassphraseKey（原 -N '""' 在 pwsh7 下会把密钥加密，
    #     sshd 加载失败 → 校验依旧必挂）；并对旧的加密主机密钥自愈重生成。
    try {
        $hostKeyDir = Join-Path $env:ProgramData 'ssh'
        if (-not (Test-Path $hostKeyDir)) { New-Item -ItemType Directory -Force -Path $hostKeyDir | Out-Null }
        foreach ($hk in @(
            @{ t = 'rsa';     b = 3072; f = 'ssh_host_rsa_key' },
            @{ t = 'ecdsa';   b = 0;    f = 'ssh_host_ecdsa_key' },
            @{ t = 'ed25519'; b = 0;    f = 'ssh_host_ed25519_key' }
        )) {
            $kp = Join-Path $hostKeyDir $hk.f
            if (Test-Path -LiteralPath $kp) {
                $c = Get-PrivateKeyCipher $kp
                if ($c -eq 'none') { continue }   # 正常密钥跳过
                # v8.1: 读不到 ≠ 密钥坏了。读不到说明 ACL 有问题；此处绝不能改名/删除，
                #       否则会把还能用的主机密钥干掉。（ACL 已在上面修过，这里只报告）
                if ($c -eq 'unreadable') {
                    Write-Warn "主机密钥 $($hk.f) 读不到（ACL 问题），跳过密钥格式检查；请以管理员运行并检查该文件 ACL"
                    continue
                }
                # v7.1: 非 OPENSSH 新格式时，识别加密 PEM（sshd 同样加载不了）；未加密 PEM 保守跳过
                if (-not $c) {
                    if (-not (Test-PrivateKeyEncryptedPem $kp)) { continue }
                    $c = 'PEM-encrypted'
                }
                # v7 自愈：带口令的主机密钥（旧版在 pwsh7 下生成）sshd 无法加载
                $stamp = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 4)
                Write-Warn "主机密钥 $($hk.f) 带口令（$c，旧版脚本/旧机拷贝所致），sshd 无法加载 — 改名保留并重新生成"
                try { Rename-Item -LiteralPath $kp -NewName "$($hk.f).broken-$stamp" -Force -ErrorAction Stop }
                catch { Remove-Item -LiteralPath $kp -Force -ErrorAction SilentlyContinue }
                if (Test-Path -LiteralPath "$kp.pub") { Rename-Item -LiteralPath "$kp.pub" -NewName "$($hk.f).pub.broken-$stamp" -Force -ErrorAction SilentlyContinue }
            }
            if (New-EmptyPassphraseKey -KeyType $hk.t -KeyPath $kp -Bits $hk.b) {
                Write-Ok "已生成主机密钥 $($hk.f)"
            } else {
                Write-Warn "主机密钥 $($hk.f) 生成失败（sshd -t 将因此失败）"
            }
        }
    } catch { Write-Warn "补齐主机密钥失败: $($_.Exception.Message)" }

    # v8.1: 主机密钥 ACL 规范化必须排在 sshd -t 之前 —— 否则"密钥全部读不到"时
    #   sshd -t 先失败、被报成"语法校验失败"并 exit 1，ACL 修复永远执行不到。
    $null = Ensure-SshDataAcls -DataDir (Join-Path $env:ProgramData 'ssh') -CfgPath $script:CfgPath

    # v5 新增：写完配置立刻做语法校验（本机排查时正是靠 sshd -t 才定位到配置问题）
    try {
        $tOut = & $sshdExe -t 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0) {
            Write-Ok "sshd_config 语法校验通过（sshd -t）"
        } else {
            # v8.1: 按输出分流 —— 这一条最常见的原因不是语法，而是主机密钥加载失败
            $tText = $tOut.Trim()
            $isKeyProblem = ($tText -match 'Bad permissions|UNPROTECTED PRIVATE KEY FILE|Unable to load host key|no hostkeys available')
            if ($isKeyProblem) {
                Write-Err "sshd -t 失败：主机密钥加载不了（不是配置语法问题）"
                ($tText -split "`r?`n") | Where-Object { $_ -match 'Try removing permissions|Bad permissions|Unable to load host key|no hostkeys' } |
                    Select-Object -Unique | ForEach-Object { Write-Host "      $($_.Trim())" -ForegroundColor Red }
                Write-Host "      含义：sshd 以 SYSTEM 加载私钥失败。私钥 ACL 只能含 SYSTEM + Administrators，" -ForegroundColor DarkYellow
                Write-Host "            owner 也必须是其中之一（见 CHANGELOG 平台事实 1）。" -ForegroundColor DarkYellow
                Write-Host "      一键修复：fix-sshd-keys.cmd" -ForegroundColor DarkYellow
            } else {
                Write-Err "sshd_config 语法校验失败（sshd -t 退出码 $LASTEXITCODE）："
                ($tText -split "`r?`n") | ForEach-Object { Write-Host "      $_" -ForegroundColor Red }
            }
            Log "sshd -t failed: $tText"
            End-Step
            exit 1
        }
    } catch { Write-Warn "无法执行 sshd -t 校验: $($_.Exception.Message)" }

    # 密钥登录准备（v4 重写）
    # v4 关键修复：把本机公钥写入【各用户自己的】~/.ssh/authorized_keys，
    # 并把该文件与 .ssh 目录的 ACL 设为「用户 + SYSTEM + Administrators」。
    # 少了 SYSTEM/Administrators 读权限，sshd 的鉴权子进程读不到文件，
    # 表现为 "Permission denied (publickey)"（本机实测踩过，排查了很久）。
    if (-not $NoKeygen) {
        # v6: 此步只能覆盖「当前用户」—— 新账号要到第 6 步才创建，这里 $script:UserReady
        # 还是空的（v5 正是因此在 -CreateUser / -AddSshUser 场景下漏写新账号的公钥）。
        # 新账号由创建成功后调用 Add-PublicKeyToUser 单独补写。
        $pkPaths = @(Add-PublicKeyToUser -UserName $env:USERNAME)
        if ($pkPaths.Count) {
            Write-Ok "公钥已写入 $env:USERNAME 的 authorized_keys（ACL: 用户 + SYSTEM + Administrators）"
            $pkPaths | ForEach-Object { Write-Host "      -> $_" -ForegroundColor DarkGray }
        } else {
            Write-Host "    当前用户 authorized_keys 暂未写入：公钥要到步骤 7 才生成（若届时仍为空见日志）" -ForegroundColor DarkGray
        }
    }

    # 防止旧的 administrators_authorized_keys 与 Match 块残留引发崩溃
    # （v6: 从 NoKeygen/公钥存在性的嵌套里提出，改为始终执行）
    if (Test-Path -LiteralPath $script:CfgPath) {
        # v8.1: 按文件自己的编码读写（原来 Get-Content 无 -Encoding + Set-Content -Encoding ascii，
        #       会把配置里非 ASCII 内容打成 '?'，且 5.1/7 产出不同字节）
        $cfgEnc = Get-TextFileEncoding -Path $script:CfgPath
        $cfgTxt = [IO.File]::ReadAllText($script:CfgPath, $cfgEnc)
        if ($cfgTxt -match '(?m)^\s*Match\s+Group\s+administrators') {
            Write-Warn "检测到 sshd_config 仍含 Match Group administrators 块（本机会崩溃），已自动注释"
            Copy-Item $script:CfgPath "$($script:CfgPath).bak-v4" -Force -ErrorAction SilentlyContinue
            $fixedTxt = ($cfgTxt -split "`r?`n" | ForEach-Object {
                if ($_ -match '^\s*Match\s+Group\s+administrators' -or $_ -match '^\s*AuthorizedKeysFile\s+__PROGRAMDATA__') { "# [v4 disabled] $_" } else { $_ }
            }) -join "`r`n"
            [IO.File]::WriteAllText($script:CfgPath, $fixedTxt, $cfgEnc)
        }
    }

    End-Step

    # ========================================================
    # 步骤 4/8: 防火墙
    # ========================================================
    Show-Step -Title "配置防火墙（TCP $Port）" -Expect "几秒" -Hint "先按规则名精确匹配（快速路径），未命中才做全量端口比对"

    if (-not $NoFirewall) {
        $myRuleName = "OpenSSH Server (sshd) - TCP $Port"
        # v5: 原写法对【每条】入站规则都调一次 Get-NetFirewallPortFilter（N+1 查询），实测 21 秒。
        # v6: 改为按规则名定向查询，不再枚举全部入站规则；并修复顺序依赖 ——
        # 原逻辑只看第一条命中的规则，内置规则与自定义规则并存时结果取决于枚举顺序。
        # v8.2: 覆盖判定必须同时看配置档(Profile)。Windows 内置规则 OpenSSH-Server-In-TCP
        #   只对 Private 生效（本机实测 Profile=Private，活动网络却是 Public），旧逻辑把它
        #   当成“已放行 22”直接跳过 —— 结果规则存在、22 却连不通，与“自动开放22端口”冲突。
        #   现在只认 Any / Domain, Private, Public 这类全档生效的规则（Get-NetFirewallRule
        #   的 Profile 是标志枚举，字符串化后即为这些取值）。
        $allProfileNames = @('Any', 'Domain, Private, Public')
        $fastHit  = @()
        $fastHit += @(Get-NetFirewallRule -DisplayName $myRuleName -ErrorAction SilentlyContinue |
                      Where-Object { $_.Direction -eq 'Inbound' -and $_.Action -eq 'Allow' -and $_.Enabled -eq 'True' })
        $fastHit += @(Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue |
                      Where-Object { $_.Direction -eq 'Inbound' -and $_.Action -eq 'Allow' -and $_.Enabled -eq 'True' })
        # 内置规则 OpenSSH-Server-In-TCP 固定指向 22，换端口时不能算数；
        # 自定义规则名里带端口（$myRuleName 精确匹配），命中即代表当前端口被覆盖。
        $fastHit = @($fastHit | Where-Object { $_.Name -ne 'OpenSSH-Server-In-TCP' -or $Port -eq 22 })
        # v8.4（回补 v7.7，接 v8.2 的配置档判定）：「存在 Allow」!=「真的放行」，还要看三件事：
        #   a) 配置档是否覆盖全部活动网络（v8.2 已有）  b) 规则是否被限定到某程序/地址（v7.7 Test-FirewallRuleUnrestricted）
        #   c) 是否有 Block 规则抵消（v7.7 Get-BlockingFirewallRule，查 ActiveStore 才看得到 GPO 下发的）
        $blocking = @(Get-BlockingFirewallRule -Port $Port)
        if ($blocking.Count -gt 0) {
            $blNames = @($blocking | ForEach-Object { "$($_.DisplayName)" } | Select-Object -First 3) -join " / "
            Write-Warn "存在入站阻止(Block)规则覆盖 TCP $Port：$blNames 。Block 优先于 Allow，放行规则会被抵消；确认后可 Remove-NetFirewallRule -Name <规则名>"
        }
        $fastFull = @($fastHit | Where-Object { "$($_.Profile)" -in $allProfileNames })
        $covered  = @($fastFull | Where-Object { Test-FirewallRuleUnrestricted -Rule $_ -SshdExe $sshdExe }).Count -gt 0

        if ($covered) {
            Write-Ok "防火墙已放行 TCP $Port（规则已存在，全配置档生效，且未限定程序/地址）"
        } else {
            # 慢速路径：兼容「别人用自定义规则放行过该端口」的情况。
            # v8.4: 逐条看规则对象（不再只拿端口过滤器），同样过 Test-FirewallRuleUnrestricted
            $existing = @()
            $restricted = @()
            foreach ($r in @(Get-NetFirewallRule -Direction Inbound -Action Allow -Enabled True -ErrorAction SilentlyContinue |
                             Where-Object { "$($_.Profile)" -in $allProfileNames })) {
                $pf = $r | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue
                if (-not $pf -or $pf.Protocol -ne 'TCP') { continue }
                if (-not (Test-FirewallPortInFilter -LocalPort $pf.LocalPort -Port $Port)) { continue }
                if (Test-FirewallRuleUnrestricted -Rule $r -SshdExe $sshdExe) { $existing += $r } else { $restricted += $r }
            }
            if ($existing.Count -gt 0) {
                Write-Ok "防火墙已放行 TCP $Port（规则已存在，全配置档生效，且未限定程序/地址）"
            } else {
                if ($restricted.Count -gt 0) {
                    $rn = @($restricted | ForEach-Object { "$($_.DisplayName)" } | Select-Object -First 3) -join " / "
                    Write-Warn "已有全配置档允许 TCP $Port 的规则，但被限定到特定程序/地址/服务/接口/认证，不算真正放开：$rn"
                }
                # 只覆盖部分配置档（典型就是内置的 Private 规则）：先点名，再补 Any 规则
                $partial = @($fastHit | Where-Object { "$($_.Profile)" -notin $allProfileNames })
                if ($partial.Count -gt 0) {
                    $seen = @($partial | ForEach-Object { "$($_.Profile)" } | Select-Object -Unique) -join " / "
                    Write-Warn "现有规则只对 [$seen] 配置档生效（公用/域网络下 $Port 连不通），正在补一条全档规则"
                }
                try {
                    New-NetFirewallRule -DisplayName $myRuleName `
                        -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port `
                        -Profile Any -Enabled True -ErrorAction Stop | Out-Null
                    # v8.2: 回读验收（对齐 v8.1 的“绝不谎报”原则）：确认规则真的对全部配置档生效
                    $rb = @(Get-NetFirewallRule -DisplayName $myRuleName -ErrorAction SilentlyContinue)
                    if (@($rb | Where-Object { "$($_.Profile)" -in $allProfileNames }).Count -gt 0) {
                        Write-Ok "防火墙已放行 TCP $Port（新建规则，全配置档 Any）"
                    } else {
                        Write-Err "防火墙规则已建，但回读到的配置档不是 Any（当前: $(($rb | ForEach-Object { "$($_.Profile)" }) -join ',')），22 在公用/域网络可能仍不通"
                    }
                } catch { Write-Warn "创建防火墙规则失败: $($_.Exception.Message)" }
            }
        }
    } else { Write-Warn "已跳过防火墙配置" }
    Write-Host "    提示: 云服务器还需在云控制台安全组放行 $Port/tcp" -ForegroundColor DarkGray
    End-Step

    # ========================================================
    # 步骤 5/8: 登录账号（v2 修复 MSA 误判）
    # ========================================================
    Show-Step -Title "配置 SSH 登录账号" -Expect "几秒" -Hint "v2 修复: 微软账号 PasswordRequired=False 不再被误判为不可用"

    $accounts = @(Get-UsableAccounts)
    if ($accounts.Count -gt 0) {
        Write-Host "    可用本地账号:" -ForegroundColor DarkGray
        $accounts | ForEach-Object { Write-Host ("      " + $_.Line) -ForegroundColor DarkGray }
    }

    if ($SkipAccount) {
        Write-Warn "已按 -SkipAccount 跳过账号配置"
    } elseif ($AddSshUser) {
        # v6: 专用 SSH 登录账号（默认 ssh/ssh），始终加入 Administrators
        $uname = $SshUserName.Trim()
        if (-not $uname -or $uname -notmatch '^[a-zA-Z0-9_.-]{1,20}$') {
            Write-Err "非法用户名: $uname（仅限 1-20 位字母/数字/_.-）"
        } else {
            $upass = $SshUserPassword
            try {
                if (-not $upass) { $upass = Get-Password "" }
                $sec = ConvertTo-SecureString $upass -AsPlainText -Force
                if (Get-LocalUser -Name $uname -ErrorAction SilentlyContinue) {
                    Enable-LocalUser -Name $uname -ErrorAction Stop
                    Set-LocalUser -Name $uname -Password $sec -PasswordNeverExpires $true -AccountNeverExpires -ErrorAction Stop
                    Write-Ok "账号 $uname 已存在：已启用 + 密码已重置"
                } else {
                    New-LocalUser -Name $uname -Password $sec -FullName 'SSH Login Account' `
                        -Description 'Dedicated SSH login account (setup-ssh.ps1)' `
                        -AccountNeverExpires -PasswordNeverExpires -ErrorAction Stop | Out-Null
                    Enable-LocalUser -Name $uname -ErrorAction SilentlyContinue
                    Write-Ok "账号 $uname 已创建"
                }
                $grp = Get-AdminGroupName
                switch (Add-UserToAdminGroup -UserName $uname) {
                    'added'   { Write-Ok "已加入 $grp 组" }
                    'already' { Write-Ok "已在 $grp 组中" }
                    default   { Write-Warn "加入管理员组失败，请手动执行: Add-LocalGroupMember -Group '$grp' -Member $uname" }
                }
                # v6: 先预建 profile 再写任何文件 —— 顺序反了会让 Windows 注册临时 profile，
                # 导致 sshd 家目录漂移、公钥登录失败（真机踩过，见 v6【7】）
                if (Initialize-UserProfile -UserName $uname -PlainPassword $upass) {
                    Write-Ok "账号 $uname 的配置文件已就绪"
                } else {
                    Write-Warn "预建账号配置文件失败，公钥将走双路径兜底（不影响密码登录）"
                }
                $script:UserReady = $uname
                # v6: 账号建在第 4 步之后，必须在此补写公钥（公钥第 8 步才有，第 8 步还会再补一次）
                $pkPaths = @(Add-PublicKeyToUser -UserName $uname)
                if ($pkPaths.Count) {
                    Write-Ok "公钥已写入 $uname 的 authorized_keys"
                    $pkPaths | ForEach-Object { Write-Host "      -> $_" -ForegroundColor DarkGray }
                }
                if ($upass -eq 'ssh' -or $upass.Length -lt 8) {
                    Write-Warn "账号 $uname 使用了弱口令（默认或过短口令）且属于管理员组，建议仅用于内网/测试环境，并尽快改密。"
                }
            } catch {
                Write-Err "创建账号失败: $($_.Exception.Message)"
                Write-Host "    若为密码策略拒绝（短口令），查看当前策略: net accounts" -ForegroundColor DarkYellow
                Write-Host "    放宽最短长度: net accounts /minpwlen:0（复杂性要求需在 secpol.msc 中调整）" -ForegroundColor DarkYellow
            }
        }
    } elseif ($EnableAdmin) {
        try {
            $pw = Get-Password $AdminPassword
            Enable-LocalUser -Name 'Administrator' -ErrorAction SilentlyContinue
            $sec = ConvertTo-SecureString $pw -AsPlainText -Force
            Set-LocalUser -Name 'Administrator' -Password $sec -ErrorAction Stop
            $script:AdminReady = $true
            Write-Ok "内置 Administrator 已启用并设置密码"
        } catch { Write-Err "启用 Administrator 失败: $($_.Exception.Message)" }
    } elseif ($CreateUser) {
        $idx = $CreateUser.IndexOf(':')
        if ($idx -gt 0) { $uname = $CreateUser.Substring(0,$idx); $upass = $CreateUser.Substring($idx+1) }
        else { $uname = $CreateUser; $upass = '' }
        $uname = $uname.Trim()
        if (-not $uname -or $uname -notmatch '^[a-zA-Z0-9_.-]{1,20}$') {
            Write-Err "非法用户名: $uname（仅限 1-20 位字母/数字/_.-）"
        } else {
            try {
                $pw = Get-Password $upass
                $sec = ConvertTo-SecureString $pw -AsPlainText -Force
                if (Get-LocalUser -Name $uname -ErrorAction SilentlyContinue) {
                    Enable-LocalUser -Name $uname -ErrorAction SilentlyContinue
                    Set-LocalUser -Name $uname -Password $sec -ErrorAction Stop
                    Write-Ok "用户 $uname 已存在，密码已更新"
                } else {
                    New-LocalUser -Name $uname -Password $sec -FullName $uname `
                        -AccountNeverExpires -PasswordNeverExpires -ErrorAction Stop | Out-Null
                    Write-Ok "用户 $uname 已创建"
                }
                if ($AdminUser) {
                    try {
                        Add-LocalGroupMember -Group (Get-AdminGroupName) -Member $uname -ErrorAction Stop
                        Write-Ok "已加入 $(Get-AdminGroupName) 组"
                    } catch { Write-Warn "加入管理员组失败: $($_.Exception.Message)" }
                }
                # v6: 先预建 profile（否则 Windows 会注册临时 profile，公钥路径漂移，见 v6【7】）
                if (Initialize-UserProfile -UserName $uname -PlainPassword $pw) {
                    Write-Ok "用户 $uname 的配置文件已就绪"
                } else {
                    Write-Warn "预建用户配置文件失败，公钥将走双路径兜底（不影响密码登录）"
                }
                $script:UserReady = $uname
            } catch { Write-Err "创建用户失败: $($_.Exception.Message)" }
        }
    } else {
        # v2 关键修复：不再因 PasswordRequired=False（微软账号）直接 exit 1
        $hasNonAdmin = @(Get-LocalUser -ErrorAction SilentlyContinue |
            Where-Object { $_.Enabled -and $_.Name -notin @('Administrator','Guest','DefaultAccount','WDAGUtilityAccount') }).Count -gt 0
        if ($hasNonAdmin) {
            Write-Ok "检测到已启用的本地账号，跳过账号创建"
            Write-Host "    若无法登录，请使用：setup-ssh.bat -EnableAdmin、-CreateUser 'user:pass' 或 -AddSshUser" -ForegroundColor DarkGray
            Write-Host "    微软账号（MSA）无法直接用于 SSH 密码登录，密钥登录不受影响。" -ForegroundColor DarkGray
        } elseif ($script:Interactive) {
            Write-Warn "未检测到可用的本地账号"
            Write-Host "  1) 启用 Administrator  2) 创建新用户  3) 跳过" -ForegroundColor DarkGray
            $c = Read-Host "选择 1/2/3"
            switch ($c) {
                '1' { $EnableAdmin = $true }
                '2' { $CreateUser = Read-Host "新用户名"; $AdminUser = $true }
                default { }
            }
            if ($EnableAdmin) {
                try {
                    $pw = Get-Password ""
                    Enable-LocalUser -Name 'Administrator' -ErrorAction SilentlyContinue
                    Set-LocalUser -Name 'Administrator' -Password (ConvertTo-SecureString $pw -AsPlainText -Force) -ErrorAction Stop
                    $script:AdminReady = $true; Write-Ok "Administrator 已配置"
                } catch { Write-Err "失败: $($_.Exception.Message)" }
            } elseif ($CreateUser) {
                try {
                    $uname = $CreateUser.Trim()
                    $pw = Get-Password ""
                    New-LocalUser -Name $uname -Password (ConvertTo-SecureString $pw -AsPlainText -Force) -FullName $uname `
                        -AccountNeverExpires -PasswordNeverExpires -ErrorAction Stop | Out-Null
                    try {
                        Add-LocalGroupMember -Group (Get-AdminGroupName) -Member $uname -ErrorAction Stop
                        Write-Ok "已加入 $(Get-AdminGroupName) 组"
                    } catch { Write-Warn "加入管理员组失败: $($_.Exception.Message)" }
                    if (-not (Initialize-UserProfile -UserName $uname -PlainPassword $pw)) {
                        Write-Warn "预建账号配置文件失败，公钥将走双路径兜底"
                    }
                    $script:UserReady = $uname; Write-Ok "用户 $uname 已创建"
                } catch { Write-Err "失败: $($_.Exception.Message)" }
            }
        } else {
            # v2: 非交互不再直接 exit 1，改为警告 + 继续（密钥登录不需要密码账号）
            Write-Warn "未检测到已启用的本地账号，且当前为非交互模式。"
            Write-Host "    密钥登录无需密码账号，脚本将继续。若需密码登录请加 -EnableAdmin、-CreateUser 或 -AddSshUser。" -ForegroundColor DarkGray
        }
    }

    # v6: 刚配置了带密码的账号，必须确认 sshd_config 没有禁用密码认证，否则账号形同虚设
    if (-not $SkipAccount -and ($script:UserReady -or $script:AdminReady) -and (Test-Path $script:CfgPath)) {
        try {
            $cfgEnc = Get-TextFileEncoding -Path $script:CfgPath
            $cfgTxt = [IO.File]::ReadAllText($script:CfgPath, $cfgEnc)
            if ($cfgTxt -match '(?m)^\s*PasswordAuthentication\s+no\s*$') {
                Copy-Item -LiteralPath $script:CfgPath -Destination "$($script:CfgPath).bak-pwauth" -Force -ErrorAction SilentlyContinue
                $cfgTxt = [regex]::Replace($cfgTxt, '(?m)^\s*PasswordAuthentication\s+no\s*$', 'PasswordAuthentication yes')
                [IO.File]::WriteAllText($script:CfgPath, $cfgTxt, $cfgEnc)
                Write-Warn "sshd_config 原为 PasswordAuthentication no，已改回 yes 以支持密码登录（备份 .bak-pwauth）"
            }
        } catch { Write-Warn "检查 PasswordAuthentication 失败: $($_.Exception.Message)" }
    }
    End-Step

    # ========================================================
    # 步骤 6/8: 默认 Shell + 启动服务
    # ========================================================
    Show-Step -Title "设置默认 Shell 并启动 sshd" -Expect "几秒"

    if ($DefaultShell -ne 'Keep') {
        $shellPath = if ($DefaultShell -eq 'PowerShell') { "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" }
                     else { "$env:SystemRoot\System32\cmd.exe" }
        try {
            New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force -ErrorAction Stop | Out-Null
            Set-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name 'DefaultShell' -Value $shellPath -ErrorAction Stop
            Write-Ok "默认 shell 已设为 $DefaultShell"
        } catch { Write-Warn "设置默认 shell 失败: $($_.Exception.Message)" }
    } else { Write-Host "    保持系统默认 shell（Keep）" }

    # v7.2: 端口占用预检 —— sshd 绑定失败同样表现为服务起不来，先把占用者点出来。
    # v8.1: 改回无条件查。v8 只在「sshd 没在跑」时才查，恰好漏掉换端口场景
    #       （旧 sshd 还在跑、新端口却被别人占着），而那正是这条预检要抓的。
    #       不再用 -State Listen 过滤（部分环境下该字段为空，会假阴性）。
    $occ = @(Get-NetTCPConnection -LocalPort $Port -ErrorAction SilentlyContinue)
    foreach ($c in $occ) {
        $pname = (Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue).ProcessName
        if ($pname -and $pname -ne 'sshd') {
            Write-Warn "端口 $Port 已被其它进程占用: PID=$($c.OwningProcess)（$pname），sshd 可能因此启动失败"
        }
    }
    # v7.2: 启动前再确保一次 SYSTEM 可读（覆盖从其它机器拷贝密钥的场景）
    # v7.3: $null = 吞掉返回值（否则控制台会多打印一行数字）
    $null = Ensure-SshDataAcls -DataDir (Join-Path $env:ProgramData 'ssh') -CfgPath $script:CfgPath

    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if (-not $svc) {
        Write-Warn "未找到 sshd 服务。尝试注册："
        $null = Register-SshdService -SshdExe $sshdExe
        $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    }
    if ($svc) {
        Set-Service -Name sshd -StartupType Automatic -ErrorAction SilentlyContinue
        try {
            # v8.1: 判据换成「服务进程是否已加载当前磁盘配置/主机密钥」，而不是「我这一趟写没写字节」。
            #   旧写法一旦漏置位就会改了配置却不重启（修复空转）；
            #   而 ACL 修不动时又会每次重跑都重启。按 mtime vs 进程启动时间对账可以自愈。
            if (-not (Test-SshdRestartNeeded -CfgPath $script:CfgPath -DataDir (Join-Path $env:ProgramData 'ssh') -MarkerPath $script:AppliedMarker)) {
                Write-Ok "sshd 已在运行且已加载当前配置，保持不变"
            } else {
                Restart-Service -Name sshd -Force -ErrorAction Stop
                Set-SshdStateMarker -CfgPath $script:CfgPath -DataDir (Join-Path $env:ProgramData 'ssh') -MarkerPath $script:AppliedMarker
                Write-Ok "sshd 已启动（开机自启）"
            }
        } catch {
            Write-Err "sshd 启动失败: $($_.Exception.Message)"
            # v7.2: 自动收集失败原因（SCM / OpenSSH 日志 / 应用崩溃 / sshd.log）—— 见文件头 v7.2【1】
            try {
                Write-Host "    ---- 自动诊断（另见日志）----" -ForegroundColor DarkYellow
                $scm = @(Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Service Control Manager'; StartTime=(Get-Date).AddMinutes(-15)} -MaxEvents 60 -ErrorAction SilentlyContinue |
                         Where-Object { $_.Message -match 'sshd|OpenSSH' } | Select-Object -First 4)
                foreach ($e in $scm) { $m = ($e.Message -replace "`r?`n", ' '); Write-Host ("    [SCM $($e.Id)] $m") -ForegroundColor DarkYellow; Log "SCM $($e.Id): $m" }
                $ops = @(Get-WinEvent -LogName 'OpenSSH/Operational' -MaxEvents 8 -ErrorAction SilentlyContinue)
                foreach ($e in $ops) { $m = ($e.Message -replace "`r?`n", ' '); Write-Host ("    [OpenSSH $($e.Id)] $m") -ForegroundColor DarkYellow; Log "OpenSSH $($e.Id): $m" }
                $app = @(Get-WinEvent -FilterHashtable @{LogName='Application'; Id=1000; StartTime=(Get-Date).AddMinutes(-15)} -MaxEvents 20 -ErrorAction SilentlyContinue |
                         Where-Object { $_.Message -match 'sshd' } | Select-Object -First 2)
                foreach ($e in $app) { $m = ($e.Message -split "`r?`n")[0]; Write-Host ("    [AppCrash] $m") -ForegroundColor DarkYellow; Log "AppCrash: $m" }
                $sl = Join-Path $env:ProgramData 'ssh\logs\sshd.log'
                if (Test-Path -LiteralPath $sl) {
                    $tail = @(Get-Content -LiteralPath $sl -Tail 8 -ErrorAction SilentlyContinue)
                    if ($tail.Count) { Write-Host "    [sshd.log 末尾]" -ForegroundColor DarkYellow; $tail | ForEach-Object { Write-Host "      $_" -ForegroundColor DarkGray } }
                }
                # v7.3: 服务配置快照（ImagePath / 账户 / 依赖）
                $qc = & sc.exe qc sshd 2>&1 | Out-String
                $qcLines = @(($qc -split "`r?`n") | Where-Object { $_ -match '\S' } | Select-Object -First 12)
                if ($qcLines.Count) { Write-Host "    [sc qc sshd]"; $qcLines | ForEach-Object { Write-Host "      $_" -ForegroundColor DarkGray } }
                # v7.3: 决定性诊断 —— 前台运行 sshd -d -e 3 秒捕获真实报错
                # （服务秒退且无事件日志时，stderr 是唯一线索；SCM 会把它丢弃）
                $dbgOut = Join-Path $env:TEMP 'sshd-debug-out.txt'
                $dbgErr = Join-Path $env:TEMP 'sshd-debug-err.txt'
                Remove-Item $dbgOut, $dbgErr -Force -ErrorAction SilentlyContinue
                $dbg = Start-Process -FilePath $sshdExe -ArgumentList @('-d', '-e') -RedirectStandardOutput $dbgOut -RedirectStandardError $dbgErr -WindowStyle Hidden -PassThru -ErrorAction Stop
                Start-Sleep -Seconds 3
                $adminProbeOk = $false
                if ($dbg -and -not $dbg.HasExited) {
                    $adminProbeOk = $true
                    $dbg.Kill()
                    Write-Host "    [探针1 管理员] sshd -d -e 启动正常（3 秒未退出）→ 继续用 SYSTEM 上下文复测" -ForegroundColor DarkYellow
                    Log "probe1 admin: running fine 3s"
                } else {
                    $lines = @(Get-Content $dbgOut, $dbgErr -ErrorAction SilentlyContinue | Where-Object { $_ })
                    if ($lines.Count) {
                        Write-Host "    [探针1 管理员 — 真实启动报错]" -ForegroundColor DarkYellow
                        $lines | Select-Object -Last 10 | ForEach-Object { Write-Host "      $_" -ForegroundColor DarkYellow; Log "sshd-dbg: $_" }
                    } else {
                        $dbgCode = if ($dbg) { $dbg.ExitCode } else { 'n/a' }
                    Write-Host ("    [探针1 管理员] 无输出退出（ExitCode=$dbgCode）—— 典型为进程被拦截或依赖缺失") -ForegroundColor DarkYellow
                    }
                }
                # v7.3 探针 2: SYSTEM 上下文复测（服务的真实运行身份）——
                # 覆盖「管理员能跑、SYSTEM 跑不了」的权限/上下文类故障
                if ($adminProbeOk) {
                    try {
                        $wrapCmd = Join-Path $env:ProgramData 'ssh\probe-system.cmd'
                        $wrapOut = Join-Path $env:ProgramData 'ssh\probe-system.txt'
                        [IO.File]::WriteAllText($wrapCmd, ('@echo off' + "`r`n" + '"' + $sshdExe + '" -d -e > "' + $wrapOut + '" 2>&1' + "`r`n"), (New-Object Text.ASCIIEncoding))
                        Remove-Item -LiteralPath $wrapOut -Force -ErrorAction SilentlyContinue
                        & schtasks.exe /create /tn 'OpSshProbe' /tr $wrapCmd /sc once /st 00:00 /ru SYSTEM /f 2>&1 | Out-Null
                        & schtasks.exe /run /tn 'OpSshProbe' 2>&1 | Out-Null
                        Start-Sleep -Seconds 3
                        & schtasks.exe /end /tn 'OpSshProbe' 2>&1 | Out-Null
                        & schtasks.exe /delete /tn 'OpSshProbe' /f 2>&1 | Out-Null
                        $sys = @(Get-Content -LiteralPath $wrapOut -ErrorAction SilentlyContinue)
                        $sysOk = @($sys | Where-Object { $_ -match 'Server listening' }).Count -gt 0
                        if ($sysOk) {
                            Write-Host "    [探针2 SYSTEM] sshd 在 SYSTEM 上下文正常监听 → 配置/密钥/权限/服务本身均正常，强烈指向安全软件/策略拦截服务启动" -ForegroundColor DarkYellow
                            Log "probe2 SYSTEM: listening OK"
                        } elseif ($sys.Count) {
                            Write-Host "    [探针2 SYSTEM 输出 — 服务同身份的真实报错]" -ForegroundColor DarkYellow
                            $sys | Select-Object -Last 10 | ForEach-Object { Write-Host "      $_" -ForegroundColor DarkYellow; Log "sshd-sysprobe: $_" }
                        } else {
                            Write-Host "    [探针2 SYSTEM] 无输出（任务可能被策略/安全软件阻止执行）" -ForegroundColor DarkYellow
                            Log "probe2 SYSTEM: no output"
                        }
                    } catch { Log "system probe failed: $($_.Exception.Message)" }
                }
            } catch { }
            if ($script:RebootPending) {
                Write-Warn "本机处于待重启状态（RebootPending）：CBS 事务未完成时 OpenSSH 服务可能拒绝启动 —— 建议先重启系统再重跑本脚本"
            }
            Write-Host "    排查: & `"$sshdExe`" -t ; sc.exe qc sshd ; Get-WinEvent -LogName 'OpenSSH/Operational' -MaxEvents 20" -ForegroundColor DarkGray
            # 自动重试一次（若服务确实未运行，先清掉探针可能留下的 sshd 进程再重试）
            if ((Get-Service -Name sshd -ErrorAction SilentlyContinue).Status -ne 'Running') {
                Get-Process -Name sshd -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            }
            Start-Sleep -Milliseconds 800
            try {
                Start-Service -Name sshd -ErrorAction Stop
                Write-Ok "sshd 已启动（重试成功）"
            } catch {
                Write-Err "sshd 仍无法启动: $($_.Exception.Message)"
                End-Step; exit 1
            }
        }
    } else { Write-Err "无法创建/找到 sshd 服务"; End-Step; exit 1 }
    End-Step
}

# ============================================================
# 步骤 7/8: 客户端配置（密钥 + ssh-agent）
# ============================================================
Show-Step -Title "客户端配置（密钥 / ssh-agent）" -Expect "十几秒" -Hint "生成密钥对、修正 ACL、配置 ssh-agent"

if (-not (Test-Path $script:SshDir)) {
    New-Item -ItemType Directory -Force -Path $script:SshDir | Out-Null
    Write-Ok "已创建 $script:SshDir"
}
# v8.1: 与 Add-PublicKeyToUser 走同一套实现（原来这里是第二份手写 icacls，
#       修一处不会作用到另一处）；失败会明确报错，不再静默。
if (-not (Set-SshUserFileAcl -AccountName $env:USERNAME -SshDir $script:SshDir)) {
    Write-Warn "当前用户 .ssh 目录的 ACL 未能达标，密钥登录可能报 Permission denied"
}

if (-not $NoKeygen) {
    foreach ($k in @(@{t='ed25519'; b=0;    f='id_ed25519'}, @{t='rsa'; b=4096; f='id_rsa'})) {
        $kp = Join-Path $script:SshDir $k.f
        if (Test-Path -LiteralPath $kp) {
            $c = Get-PrivateKeyCipher $kp
            if ($c -eq 'unreadable') {
                Write-Warn "现有私钥 $($k.f) 读不到（ACL 问题）—— 下面会重建 ACL；仍读不到请以管理员运行"
            } elseif ($c -and $c -ne 'none') {
                # v7: 历史遗留 —— 旧版脚本在 pwsh7 下把 "" 当口令，密钥被加密，ssh/ssh-add 会要口令。
                # 不自动重建：该公钥可能已授权到其它服务器，重建等于更换身份。
                Write-Warn "现有私钥 $($k.f) 带口令（cipher=$c，疑旧版脚本 pwsh7 下生成），密钥自检将失败。"
                Write-Host "        如需无口令密钥：先备份 $kp 及其 .pub，删除后重跑本脚本（注意已分发的公钥授权需重新配置）。" -ForegroundColor DarkYellow
            } else {
                Write-Host "    已存在密钥: $($k.f)" -ForegroundColor DarkGray
            }
            continue
        }
        try {
            if (New-EmptyPassphraseKey -KeyType $k.t -KeyPath $kp -Bits ([int]$k.b) -Comment "$env:USERNAME@$env:COMPUTERNAME") {
                Write-Ok "已生成 $($k.f)"
            } else {
                Write-Warn "生成 $($k.f) 失败（见日志）"
            }
        } catch { Write-Warn "生成 $($k.f) 失败: $($_.Exception.Message)" }
    }
    # 修正私钥 ACL，否则 ssh 报 UNPROTECTED PRIVATE KEY FILE
    # v8.1: 改用精确重建 + 回读 —— 原来 icacls 授权失败会留下“空 DACL”
    #       （连属主都读不了私钥），却照样打印“已收紧”。
    $keyAclOk = $true
    $meSid = $null
    try { $meSid = ([Security.Principal.WindowsIdentity]::GetCurrent()).User.Value } catch { }
    foreach ($k in @('id_ed25519','id_rsa')) {
        $kp = Join-Path $script:SshDir $k
        if (-not (Test-Path -LiteralPath $kp)) { continue }
        if (-not $meSid) { $keyAclOk = $false; Write-Err "无法取得当前用户 SID，私钥 $k 的 ACL 未收紧"; continue }
        $null = Set-AclExact -Path $kp -SidList @($meSid) -Rights 'Read'
        $gotSids = @()
        try { $gotSids = @((Get-Acl -LiteralPath $kp).Access | ForEach-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value }) } catch { }
        if ($gotSids -notcontains $meSid) {
            $keyAclOk = $false
            Write-Err "私钥 $k 的 ACL 未能收紧（当前用户读不到该文件），ssh 将报 bad permissions"
        }
    }
    if ($keyAclOk) { Write-Ok "私钥 ACL 已收紧（仅当前用户可读）" }
}

# v6: 密钥对刚在第 8 步生成 —— 第 4/6 步执行时公钥可能还不存在（全新机器首次运行），
# 在此为相关用户补写 authorized_keys，否则第 9 步密钥登录自检必然失败。
# 幂等：公钥已在文件里时不会重复追加。
if (Test-Path (Join-Path $script:SshDir 'id_ed25519.pub')) {
    $keyUsers = @($env:USERNAME, $script:UserReady) | Where-Object { $_ } | Select-Object -Unique
    foreach ($u in $keyUsers) {
        $pkPaths = @(Add-PublicKeyToUser -UserName $u)
        if ($pkPaths.Count) {
            Write-Ok "公钥已写入用户 $u 的 authorized_keys"
            $pkPaths | ForEach-Object { Write-Host "      -> $_" -ForegroundColor DarkGray }
        }
    }
}

$agent = Get-Service ssh-agent -ErrorAction SilentlyContinue
if ($agent) {
    if (-not $isAdmin) {
        Write-Host "    ssh-agent 服务需管理员权限才能改为自动启动（当前已跳过）" -ForegroundColor DarkGray
    } else {
        try {
            Set-Service ssh-agent -StartupType Automatic -ErrorAction Stop
            Start-Service ssh-agent -ErrorAction SilentlyContinue
            Write-Ok "ssh-agent 已设为自动启动并运行"
            # v5 修复：这里原本传的是「公钥文件的内容」，而 ssh-add 需要的是
            # 「私钥文件的路径」。参数类型都不对，且输出被 Out-Null 吞掉，
            # 于是一直静默失败 —— 表现为 ssh-add -l 永远 "The agent has no identities"。
            $privKey = Join-Path $script:SshDir 'id_ed25519'
            if (Test-Path $privKey) {
                $privCipher = Get-PrivateKeyCipher $privKey
                if ($privCipher -eq 'unreadable') {
                    Write-Warn "跳过 ssh-add：私钥读不到（ACL 问题），先修 ACL 再重跑"
                } elseif ($privCipher -and $privCipher -ne 'none') {
                    # v7.1: 带口令私钥会让 ssh-add 交互索要口令，无人值守下会悬挂
                    Write-Warn "跳过 ssh-add：私钥带口令（$privCipher），无人值守运行会卡在口令提示"
                } else {
                    # v6: 同自检，2>&1 的 stderr 会带 NativeCommandError 装饰，转纯文本
                    $addOut = @(& ssh-add.exe $privKey 2>&1 | ForEach-Object { "$_" }) -join "`n"
                    Log "ssh-add: $($addOut.Trim())"
                    $agentList = @(& ssh-add.exe -l 2>&1 | ForEach-Object { "$_" }) -join "`n"
                    if ($agentList -match 'no identities|没有') {
                        Write-Warn "ssh-add 未成功加入密钥: $($addOut.Trim())"
                    } else {
                        Write-Host "    代理中的密钥: $($agentList.Trim())" -ForegroundColor DarkGray
                    }
                }
            }
        } catch { Write-Warn "配置 ssh-agent 失败: $($_.Exception.Message)" }
    }
} else { Write-Warn "未找到 ssh-agent 服务" }
End-Step

# ============================================================
# 步骤 8/8: 验证 + 输出（v7 起总步数动态：正常 8 步 / 预检卸载 2 步 / 客户端 4 步）
# ============================================================
Show-Step -Title "验证与输出" -Expect "几秒" -Hint "端口监听 + 回环连接 + 汇总连接信息"

if (-not $ClientOnly) {
    # v8: 用直接 TCP 连接判定（毫秒级、不依赖 NetTCPIP 模块），并轮询等待监听，
    #     取代原来「盲等 2 秒 + Test-NetConnection」的写法（后者单次 1.2-2.0 秒）。
    #     注意 Get-NetTCPConnection -State Listen 在部分环境下状态字段为空，用它判定会假阴性。
    $tcpOk = $false
    for ($i = 0; $i -lt 20; $i++) {
        if (Test-TcpPort -Port $Port -TimeoutMs 500) { $tcpOk = $true; break }
        Start-Sleep -Milliseconds 500
    }
    if ($tcpOk) { Write-Ok "端口 $Port 已监听且可建立 TCP 连接 (127.0.0.1)" }
    else { Write-Err "端口 $Port 无响应（sshd 未监听）"; $script:VerifyFailed = $true }

    # v5 新增：真实密钥登录自检 —— 这是整套脚本里最有价值的一步。
    # TCP 能通不代表能登录：本机曾出现 TCP 测试全绿、公钥鉴权却全挂的情况，
    # 根因是 authorized_keys 的 ACL 缺少 SYSTEM/Administrators。
    # 有这一步，同类问题会在安装当场暴露并给出确切修法，而不是留到用户第一次连接时才炸。
    $loginUser = if ($script:UserReady) { $script:UserReady } else { $env:USERNAME }
    $privKey   = Join-Path $script:SshDir 'id_ed25519'
    if (Test-Path $privKey) {
        Write-Host "    密钥登录自检中（$loginUser@127.0.0.1 -p $Port）..." -ForegroundColor DarkGray
        $ssArgs = @('-i', $privKey, '-o','BatchMode=yes','-o','StrictHostKeyChecking=no',
                    '-o','UserKnownHostsFile=NUL','-o','LogLevel=ERROR','-o','ConnectTimeout=10','-p',"$Port",
                    "$loginUser@127.0.0.1", 'echo SSH_SELFTEST_OK')
        # v6: 2>&1 捕获的原生 stderr 会变成带装饰的 ErrorRecord（NativeCommandError 噪音），
        # 用 "$_" 转纯文本，失败提示里只保留有效信息
        $lt = @(& ssh.exe @ssArgs 2>&1 | ForEach-Object { "$_" }) -join "`n"
        if ($LASTEXITCODE -eq 0 -and $lt -match 'SSH_SELFTEST_OK') {
            Write-Ok "密钥登录自检通过"
        } else {
            Write-Err "密钥登录自检失败（端口通，但登不上）"
            Write-Host "      按下列顺序排查:" -ForegroundColor DarkYellow
            Write-Host "      1) authorized_keys 或 .ssh 目录的 ACL 缺少 SYSTEM / Administrators。" -ForegroundColor DarkYellow
            Write-Host "         Windows 上 sshd 的鉴权子进程以特权身份读该文件，而 SYSTEM 不像" -ForegroundColor DarkYellow
            Write-Host "         Linux root 那样绕过 ACL，缺读权限即报 publickey 失败。修复:" -ForegroundColor DarkYellow
            Write-Host "         icacls `"$env:USERPROFILE\.ssh`" /grant '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F'" -ForegroundColor DarkYellow
            Write-Host "      2) sshd_config 是否残留 Match Group administrators 块（本机会崩溃）。" -ForegroundColor DarkYellow
            Write-Host "      3) 账号是否启用: Get-LocalUser -Name '$loginUser'" -ForegroundColor DarkYellow
            Write-Host "      原始输出: $($lt.Trim())" -ForegroundColor DarkGray
            $script:VerifyFailed = $true
            Log "selftest failed: $($lt.Trim())"
        }
    } else {
        Write-Host "    跳过登录自检（未找到私钥 $privKey）" -ForegroundColor DarkGray
    }

    # v2: 抓取本机指纹，方便客户端 known_hosts 核对
    try {
        $fps = @(Get-HostKeyFingerprints)
        if ($fps.Count) {
            foreach ($f in $fps) { Write-Host "    主机密钥: $f" -ForegroundColor DarkGray }
        } else {
            Write-Host "    主机密钥指纹不可读（需要管理员权限，ACL 仅 SYSTEM + Administrators）" -ForegroundColor DarkGray
        }
    } catch { }
}

$ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and $_.PrefixOrigin -ne 'WellKnown' } |
    Select-Object -ExpandProperty IPAddress -Unique)

Write-Host ""
Write-Host "================ 连接信息 ================" -ForegroundColor Cyan
if ($ips.Count -gt 0) { Write-Host "本机 IPv4 : $($ips -join ', ')" }
Write-Host "计算机名  : $env:COMPUTERNAME"
Write-Host "当前用户  : $env:USERNAME"
if (-not $ClientOnly) {
    Write-Host "SSH 端口  : $Port"
    Write-Host "客户端    : $((Get-Command ssh.exe -ErrorAction SilentlyContinue).Source)"
    Write-Host "客户端版本: $(& ssh.exe -V 2>&1 | Select-Object -First 1)"
    Write-Host ""
    if ($script:UserReady) {
        Write-Host "可登录账号: $script:UserReady" -ForegroundColor Green
        Write-Host "连接命令  : ssh $script:UserReady@<本机IP> -p $Port"
        if ($AddSshUser) {
            $pwShown = if ($script:RandomPassword) { $script:RandomPassword } else { $SshUserPassword }
            if ($pwShown) {
                Write-Host "账号口令  : $pwShown   （建议首次登录后修改）" -ForegroundColor Yellow
                $script:PasswordShown = $true
            }
        }
    } elseif ($script:AdminReady) {
        Write-Host "可登录账号: Administrator" -ForegroundColor Green
        Write-Host "连接命令  : ssh Administrator@<本机IP> -p $Port"
    } else {
        Write-Host "连接命令  : ssh $env:USERNAME@<本机IP> -p $Port" -ForegroundColor Green
    }
    if (-not $SkipAccount -and -not $script:AdminReady -and -not $script:UserReady) {
        Write-Host "提示      : 微软账号不能直接用于 SSH 密码登录，请用密钥登录" -ForegroundColor DarkGray
    }
}
Write-Host "密钥目录  : $script:SshDir"
if ($script:RandomPassword -and -not $script:PasswordShown) {
    Write-Host "随机密码  : $script:RandomPassword  （请立即保存）" -ForegroundColor Yellow
}
Write-Host "日志文件  : $script:LogPath" -ForegroundColor DarkGray
Write-Host "=========================================" -ForegroundColor Cyan
End-Step

Write-Host ""
if ($script:VerifyFailed) {
    Write-Err "完成，但自检未通过 —— 连接前请按上面的提示排查（退出码 1）。"
    exit 1
}
Write-Host "[+] 完成。首次连接若提示确认指纹，输入 yes。" -ForegroundColor Green
exit 0

#endregion ===== 主流程 =====
