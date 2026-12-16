# Fix OpenSSH host key permissions so the sshd SERVICE (SYSTEM) can load them.
# Symptom this fixes: "sshd -t" passes as admin, but the service fails to start
# (SCM event 7034 / log shows "UNPROTECTED PRIVATE KEY FILE ... too open" /
#  "no hostkeys available -- exiting").
#
# Requirement (verified on real machines):
#   a) DACL must contain ONLY {SYSTEM, Administrators}, both Allow + FullControl;
#   b) the file OWNER must also be SYSTEM or Administrators.
#   Both are needed. Admin-run "sshd -t" passes without them because the admin
#   token is on the allow-list, but the service runs as SYSTEM and is not.
#
# v2 (2026-11-12): rewritten to match setup-ssh.ps1 v8.1
#   - icacls /remove cannot drop ACEs whose SID cannot be resolved (orphan SIDs from
#     another machine / a deleted account / a domain migration): it returns exit 1332
#     and leaves the ACE in place -- that is exactly the "keys copied from elsewhere"
#     case this tool exists for.
#   - icacls /inheritance:r COPIES inherited ACEs as explicit ones, so they survive.
#   - Therefore the DACL is rebuilt with .NET: SetAccessRuleProtection($true,$false)
#     (protect + do NOT keep a copy) and only the two allow-list ACEs are added.
#   - The owner is changed separately (icacls /setowner only touches the owner) and
#     the result is read back. Success is only reported after a verified read-back.
$ErrorActionPreference = 'Continue'

$keep      = @('S-1-5-18', 'S-1-5-32-544')   # SYSTEM / Administrators
$dir       = Join-Path $env:ProgramData 'ssh'

Write-Host "OpenSSH host key permission fix (v2)"
Write-Host ("Dir: " + $dir)
Write-Host ""

function Set-AclExact {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string[]]$SidList)
    try {
        $acl = New-Object System.Security.AccessControl.FileSecurity
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($sid in $SidList) {
            $id = New-Object System.Security.Principal.SecurityIdentifier($sid)
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($id, 'FullControl', 'None', 'None', 'Allow')))
        }
        # DACL only. Set-Acl is atomic: mixing SetOwner in here makes the whole call
        # fail when the caller lacks the privilege, and then even the DACL is not applied.
        Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
        return $true
    } catch {
        Write-Host ("[ERR]   DACL write failed: " + $Path + " : " + $_.Exception.Message)
        return $false
    }
}

# Returns 'ok' / 'bad' / 'unknown' (unknown = ACL cannot be read, usually not elevated).
function Test-Compliant {
    param([Parameter(Mandatory)][string]$Path)
    $acl = $null
    try { $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop } catch { return 'unknown' }
    try {
        $ownerSid = $null
        try { $ownerSid = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value } catch { return 'bad' }
        if (-not $ownerSid -or ($keep -notcontains $ownerSid)) { return 'bad' }
        $have = @{}
        foreach ($ace in @($acl.Access)) {
            if ($ace.AccessControlType -ne 'Allow') { return 'bad' }
            $sid = $null
            try { $sid = $ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { return 'bad' }
            if ($keep -notcontains $sid) { return 'bad' }
            if (($ace.FileSystemRights -band [Security.AccessControl.FileSystemRights]::FullControl) -ne [Security.AccessControl.FileSystemRights]::FullControl) { return 'bad' }
            $have[$sid] = $true
        }
        if ($have['S-1-5-18'] -and $have['S-1-5-32-544']) { return 'ok' }
        return 'bad'
    } catch { return 'bad' }
}

$keys = @(Get-ChildItem -LiteralPath $dir -Filter 'ssh_host_*_key' -File -ErrorAction SilentlyContinue)
if (-not $keys.Count) { Write-Host "[X] No ssh_host_*_key files found in $dir"; exit 1 }

$bad = 0
$unknown = 0
foreach ($k in $keys) {
    $f = $k.FullName
    $state = Test-Compliant -Path $f
    if ($state -eq 'ok') {
        Write-Host ("[ok]    " + $f)
        continue
    }
    if ($state -eq 'unknown') {
        $unknown++
        Write-Host ("[?]     " + $f)
        Write-Host  "        Cannot read this file's ACL - needs an elevated prompt."
        continue
    }
    $null = Set-AclExact -Path $f -SidList $keep
    $ownerSid = $null
    try { $ownerSid = (Get-Acl -LiteralPath $f).GetOwner([Security.Principal.SecurityIdentifier]).Value } catch { }
    if (-not $ownerSid -or ($keep -notcontains $ownerSid)) {
        & icacls.exe $f /setowner '*S-1-5-32-544' 2>&1 | Out-Null
    }
    if ((Test-Compliant -Path $f) -eq 'ok') {
        Write-Host ("[fixed] " + $f)
    } else {
        $bad++
        $nowOwner = ''
        try { $nowOwner = (Get-Acl -LiteralPath $f).GetOwner([Security.Principal.SecurityIdentifier]).Value } catch { }
        Write-Host ("[FAIL]  " + $f)
        Write-Host ("        owner is now: " + $nowOwner)
        Write-Host  "        Owner must be SYSTEM or Administrators. /setowner needs elevation"
        Write-Host  "        (SeRestorePrivilege) - run this from an elevated prompt."
    }
}

Write-Host ""
if ($unknown -gt 0) {
    Write-Host ("[!] " + $unknown + " key(s) could not be checked without admin rights.")
    Write-Host  "    Right-click fix-sshd-keys.cmd -> Run as administrator (it self-elevates)."
    Write-Host ""
}
if ($bad -gt 0) {
    Write-Host ("[X] " + $bad + " key(s) still not compliant - sshd will refuse to load them.")
    Write-Host "    Fix the owner manually (admin prompt):"
    Write-Host "      icacls <key> /setowner '*S-1-5-32-544'"
    Write-Host ""
}

Write-Host "Trying to start sshd service..."
try {
    Start-Service -Name sshd -ErrorAction Stop
    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    Write-Host ("[+] sshd is now: " + $svc.Status + " (StartType=" + $svc.StartType + ")")
} catch {
    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -eq 'Running') {
        Write-Host ("[+] sshd is already running (StartType=" + $svc.StartType + ")")
    } else {
        Write-Host ("[X] sshd still failed to start: " + $_.Exception.Message)
        Write-Host "    Run the full wizard or check: Get-WinEvent -LogName 'OpenSSH/Operational' -MaxEvents 20"
    }
}
Write-Host ""
Write-Host "Done."
if ($bad -gt 0) { exit 1 }
exit 0
