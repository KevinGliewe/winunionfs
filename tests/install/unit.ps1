# unit.ps1 - unit-level checks of the functions of install.ps1 and uninstall.ps1.
#
# tests\install\run.ps1 starts this script in Windows PowerShell 5.1 and in PowerShell 7. It
# takes the functions out of the scripts (PowerShell parser, nothing of the scripts runs) and
# checks them one by one: version comparison, WinFsp detection (on a test registry key below
# HKCU\Software\WinUnionFs-Test, never the real WinFsp key), the PATH logic on strings and on a
# test registry key, and the checks of the install folder. It changes nothing outside -Work and
# the test registry key, which it removes at the end.
#
# Prints one line "PASS <id> ..." or "FAIL <id> ..." per check; exit code 1 when one failed.
param(
    [Parameter(Mandatory)][string]$Repo,
    [Parameter(Mandatory)][string]$Work,
    [Parameter(Mandatory)][string]$Tag,
    # The test registry key below HKCU (run.ps1 gives one per run, so that two runs at the
    # same time do not remove each other's key).
    [string]$TestKey = ''
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$script:failed = 0
function Report([string]$Id, [bool]$Ok, [string]$Text) {
    if ($Ok) { Write-Host "PASS $Tag $Id $Text" } else { Write-Host "FAIL $Tag $Id $Text"; $script:failed++ }
}

# Returns the text of each function in the main function (Install-WinUnionFs or
# Uninstall-WinUnionFs) of a script, by name.
function Get-NestedFunctions([string]$Path, [string]$Main) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw "$Path does not parse: $($errors[0].Message)" }
    $outer = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Main }, $true))
    if ($outer.Count -ne 1) { throw "$Path must have exactly one function $Main, it has $($outer.Count)" }
    $result = @{}
    foreach ($s in $outer[0].Body.EndBlock.Statements) {
        if ($s -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $result[$s.Name] = $s.Extent.Text }
    }
    return $result
}

$installPath = Join-Path $Repo 'install.ps1'
$uninstallPath = Join-Path $Repo 'uninstall.ps1'
$inst = Get-NestedFunctions $installPath 'Install-WinUnionFs'
$uninst = Get-NestedFunctions $uninstallPath 'Uninstall-WinUnionFs'
foreach ($k in $inst.Keys) { . ([scriptblock]::Create($inst[$k])) }

$testKeyRoot = 'Software\WinUnionFs-Test'
if ($TestKey) { $testKey = $TestKey } else { $testKey = "$testKeyRoot\unit-$Tag" }
if ($testKey -notmatch '^Software\\WinUnionFs-Test\\') { throw "the test key must be below $testKeyRoot" }
New-Item -ItemType Directory -Force -Path $Work | Out-Null
$junctions = @()

function Get-DirAcl([string]$Dir) {
    $di = [IO.DirectoryInfo]::new($Dir)
    if ($di.PSObject.Methods['GetAccessControl']) { return $di.GetAccessControl() }
    return [IO.FileSystemAclExtensions]::GetAccessControl($di)
}
# Lets the local group Users change files in a scratch folder (like C:\ does for new folders).
function Grant-UsersWrite([string]$Dir) {
    $di = [IO.DirectoryInfo]::new($Dir)
    $acl = Get-DirAcl $Dir
    $sid = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-545')
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'Modify', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
    if ($di.PSObject.Methods['SetAccessControl']) { $di.SetAccessControl($acl) } else { [IO.FileSystemAclExtensions]::SetAccessControl($di, $acl) }
}

try {
    # ---- U1: the shared functions of install.ps1 and uninstall.ps1 are the same ----
    $shared = @('Get-FullPathNoSlash', 'Get-EntryKind', 'Remove-OwnEntry', 'Get-LinkInPath', 'Read-InstallManifest', 'Get-NormalPathEntry', 'Test-PathValueHas',
        'Add-PathValueEntry', 'Remove-PathValueEntry', 'Set-UserPathEntry', 'Get-PathKey',
        'Send-EnvironmentChange', 'Get-RunningPids', 'Test-FileLocked', 'Get-EnvSetting', 'Test-EnvFlag')
    $diff = @($shared | Where-Object { -not $uninst.ContainsKey($_) -or $uninst[$_] -cne $inst[$_] })
    Report 'U1' ($diff.Count -eq 0) "shared functions of install.ps1 and uninstall.ps1 are equal (differ: $($diff -join ', '))"

    # ---- U2: the WinFsp setup URL and SHA-256 agree with the CI workflow ----
    $ci = Get-Content -LiteralPath (Join-Path $Repo '.github\workflows\ci.yml') -Raw
    $is = Get-Content -LiteralPath $installPath -Raw
    $ciUrl = [regex]::Match($ci, 'WINFSP_MSI_URL:\s*(\S+)').Groups[1].Value
    $ciSha = [regex]::Match($ci, 'WINFSP_MSI_SHA256:\s*([0-9A-Fa-f]{64})').Groups[1].Value
    $inUrl = [regex]::Match($is, "\`$WinFspMsiUrl = '([^']+)'").Groups[1].Value
    $inSha = [regex]::Match($is, "\`$WinFspMsiSha256 = '([0-9A-Fa-f]{64})'").Groups[1].Value
    Report 'U2' ($ciUrl -and $ciUrl -eq $inUrl -and $ciSha -and $ciSha -ieq $inSha) "WinFsp URL and SHA-256 equal in ci.yml and install.ps1 ($inUrl)"

    # ---- U3: the scripts are plain ASCII (Windows PowerShell 5.1 reads them as ANSI) ----
    $nonAscii = @(@($installPath, $uninstallPath) | Where-Object { [IO.File]::ReadAllBytes($_) | Where-Object { $_ -gt 127 } | Select-Object -First 1 })
    Report 'U3' ($nonAscii.Count -eq 0) 'install.ps1 and uninstall.ps1 are ASCII only'

    # ---- U4: the repository is set in one place of install.ps1 ----
    $owner = ([regex]::Matches($is, "(?m)^\s*\`$Repo = '")).Count
    $repoOk = $is -match "(?m)^\s*\`$Repo = 'KevinGliewe/winunionfs'\r?$"
    Report 'U4' ($owner -eq 1 -and $repoOk) "install.ps1 sets `$Repo in one place ($owner), to KevinGliewe/winunionfs ($repoOk)"

    # ---- U19: each script is one statement "& { ... }" without a parameter block at the top ----
    # So "irm | iex" leaves nothing in the caller's scope, and a cut-off text does not parse.
    $u19 = @()
    foreach ($sp in @($installPath, $uninstallPath)) {
        $t = $null; $e = $null
        $a = [System.Management.Automation.Language.Parser]::ParseFile($sp, [ref]$t, [ref]$e)
        $st = @($a.EndBlock.Statements)
        $one = $st.Count -eq 1 -and $null -eq $a.ParamBlock -and $null -eq $a.BeginBlock -and $null -eq $a.ProcessBlock -and $st[0] -is [System.Management.Automation.Language.PipelineAst] -and @($st[0].PipelineElements).Count -eq 1
        if ($one) {
            $cmd = $st[0].PipelineElements[0]
            $one = $cmd -is [System.Management.Automation.Language.CommandAst] -and [string]$cmd.InvocationOperator -eq 'Ampersand' -and
                @($cmd.CommandElements).Count -eq 1 -and $cmd.CommandElements[0] -is [System.Management.Automation.Language.ScriptBlockExpressionAst]
        }
        # Nothing may follow the last '}' but white space (a cut must lose that '}').
        $one = $one -and $a.Extent.Text.TrimEnd().EndsWith('}') -and $st[0].Extent.EndOffset -eq $a.Extent.Text.TrimEnd().Length
        if (-not $one) { $u19 += [IO.Path]::GetFileName($sp) }
    }
    Report 'U19' ($u19.Count -eq 0) "install.ps1 and uninstall.ps1 are one statement '& { ... }' with no parameter block at the top $($u19 -join ', ')"

    # ---- U20: the start and the end of the two scripts are the same code ----
    # The start: the local settings before the first function. The end: the part "How this
    # file runs". Only the function name, the -ScriptDir lines and the messages may differ.
    function Get-ScriptFrame([string]$Path) {
        $lines = @([IO.File]::ReadAllLines($Path))
        $first = -1; $fn = -1; $how = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($first -lt 0 -and $lines[$i] -ceq '& {') { $first = $i }
            elseif ($first -ge 0 -and $fn -lt 0 -and $lines[$i] -match '^\s*function ') { $fn = $i }
            if ($lines[$i] -match '^\s*# ---- How this file runs') { $how = $i }
        }
        if ($first -lt 0 -or $fn -lt 0 -or $how -lt 0) { return $null }
        $top = @($lines[($first + 1)..($fn - 1)] | Where-Object { $_.Trim() -and $_ -notmatch '^\s*#' })
        $end = @($lines[$how..($lines.Count - 1)] | Where-Object { $_.Trim() -and $_ -notmatch '^\s*#' -and $_ -notmatch 'Write-Host' } | ForEach-Object { $_.Replace('Uninstall-WinUnionFs', 'Install-WinUnionFs').Replace(' -ScriptDir $scriptDir', '') } | Where-Object { $_ -notmatch '\$scriptDir' })
        return [pscustomobject]@{ Top = ($top -join "`n"); End = ($end -join "`n") }
    }
    $fi = Get-ScriptFrame $installPath; $fu = Get-ScriptFrame $uninstallPath
    $u20 = $null -ne $fi -and $null -ne $fu -and $fi.Top -ceq $fu.Top -and $fi.End -ceq $fu.End -and $fi.Top -match 'PSDefaultParameterValues = @\{\}' -and $fi.Top -match 'WhatIfPreference = \$false' -and $fi.End -match 'ReferenceEquals'
    Report 'U20' $u20 "install.ps1 and uninstall.ps1 have the same local settings at the start and the same code in 'How this file runs'"

    # ---- U5: version comparison ----
    $cases = @(
        @('0.1.0', '0.1.0', 0), @('0.1.0', '0.1.1', -1), @('0.2.0', '0.10.0', -1), @('1.0.0', '0.99.99', 1),
        @('0.1.0-dev.1', '0.1.0', -1), @('0.1.0', '0.1.0-dev.1', 1), @('0.1.0-a', '0.1.0-b', -1)
    )
    $bad = @($cases | Where-Object { (Compare-ReleaseVersion $_[0] $_[1]) -ne $_[2] })
    $okV = (Test-ReleaseVersion '0.1.0') -and (Test-ReleaseVersion '0.1.0-dev.1a2b') -and -not (Test-ReleaseVersion '0.1') -and -not (Test-ReleaseVersion '0.1.0;x')
    Report 'U5' ($bad.Count -eq 0 -and $okV) "Compare-ReleaseVersion and Test-ReleaseVersion ($($bad.Count) wrong)"

    # ---- U6-U10: WinFsp detection on a test key ----
    $wfKey = "HKCU:\$testKey\WinFsp"
    $st = Get-WinFspState $wfKey ([version]'2.0')
    Report 'U6' (-not $st.Found -and -not $st.Ok -and $st.Reason -match 'not installed') "no registry key: missing ($($st.Reason))"

    $wfDir = Join-Path $Work 'winfsp'
    New-Item -ItemType Directory -Force -Path (Join-Path $wfDir 'bin') | Out-Null
    New-Item -Force -Path $wfKey | Out-Null
    Set-ItemProperty -LiteralPath $wfKey -Name InstallDir -Value ($wfDir + '\')
    $st = Get-WinFspState $wfKey ([version]'2.0')
    Report 'U7' (-not $st.Found -and -not $st.Ok -and $st.Reason -match 'missing') "key without the DLL: missing ($($st.Reason))"

    # A file without version data stands for a damaged or foreign DLL.
    [IO.File]::WriteAllBytes((Join-Path $wfDir 'bin\winfsp-x64.dll'), [byte[]](1, 2, 3))
    $st = Get-WinFspState $wfKey ([version]'2.0')
    Report 'U8' ($st.Found -and -not $st.Ok -and $st.Reason -match 'cannot be read') "DLL without a version: not usable ($($st.Reason))"

    $realDll = $null
    try {
        $rd = [string](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\WOW6432Node\WinFsp' -Name InstallDir -ErrorAction Stop).InstallDir
        if (Test-Path -LiteralPath (Join-Path $rd 'bin\winfsp-x64.dll')) { $realDll = Join-Path $rd 'bin\winfsp-x64.dll' }
    } catch { $realDll = $null }
    if ($realDll) {
        # A copy of the installed WinFsp DLL (read only) gives a real version.
        Copy-Item -LiteralPath $realDll -Destination (Join-Path $wfDir 'bin\winfsp-x64.dll') -Force
        $st = Get-WinFspState $wfKey ([version]'2.0')
        Report 'U9' ($st.Found -and $st.Ok -and $st.Version.Major -ge 2) "copy of the installed DLL: usable, version $($st.Version)"
        $st = Get-WinFspState $wfKey ([version]'99.0')
        Report 'U10' ($st.Found -and -not $st.Ok -and $st.Reason -match 'too old') "minimum 99.0: too old ($($st.Reason))"
    } else {
        Write-Host "SKIP $Tag U9 U10 WinFsp is not installed on this machine, no DLL with a version to copy"
    }

    # ---- U11: PATH logic on strings ----
    $ok = $true
    $ok = $ok -and ((Add-PathValueEntry '' 'C:\A') -eq 'C:\A')
    $ok = $ok -and ((Add-PathValueEntry 'C:\X;C:\Y' 'C:\A') -eq 'C:\X;C:\Y;C:\A')
    $ok = $ok -and ((Add-PathValueEntry 'C:\X;C:\Y;' 'C:\A') -eq 'C:\X;C:\Y;C:\A')
    $ok = $ok -and ((Add-PathValueEntry 'C:\X;c:\a\;C:\Y' 'C:\A') -eq 'C:\X;c:\a\;C:\Y')
    $ok = $ok -and ((Add-PathValueEntry '%SystemRoot%\x' "$env:SystemRoot\x") -eq '%SystemRoot%\x')
    $ok = $ok -and ((Remove-PathValueEntry 'C:\X;C:\A;C:\Y;c:\a\' 'C:\A') -eq 'C:\X;C:\Y')
    $ok = $ok -and ((Remove-PathValueEntry 'C:\X;C:\AB' 'C:\A') -eq 'C:\X;C:\AB')
    $ok = $ok -and ((Remove-PathValueEntry 'C:\A' 'C:\A') -eq '')
    $ok = $ok -and (Test-PathValueHas 'C:\X;"C:\With Space\";C:\Y' 'C:\With Space')
    Report 'U11' $ok 'PATH add, no duplicate, remove only the entry, case, trailing backslash, %VAR%'

    # ---- U12: PATH on a test key: the value type stays, no duplicate, remove restores ----
    $pk = "$testKey\Env"
    $env:WINUNIONFS_INSTALL_TEST_PATH_KEY = $pk
    try { $k = Get-PathKey } finally { Remove-Item Env:\WINUNIONFS_INSTALL_TEST_PATH_KEY }
    $reg = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($pk)
    $reg.SetValue('Path', 'C:\X;%TEMP%\Y', [Microsoft.Win32.RegistryValueKind]::String)
    $reg.Close()
    $c1 = Set-UserPathEntry $k 'C:\Inst Dir' $false
    $c2 = Set-UserPathEntry $k 'C:\Inst Dir' $false
    $reg = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($pk)
    $v1 = $reg.GetValue('Path', '', 'DoNotExpandEnvironmentNames'); $kind1 = $reg.GetValueKind('Path'); $reg.Close()
    $c3 = Set-UserPathEntry $k 'C:\Inst Dir' $true
    $reg = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($pk)
    $v2 = $reg.GetValue('Path', '', 'DoNotExpandEnvironmentNames'); $kind2 = $reg.GetValueKind('Path'); $reg.Close()
    Report 'U12' ($k -eq $pk -and $c1 -and -not $c2 -and $c3 -and $v1 -eq 'C:\X;%TEMP%\Y;C:\Inst Dir' -and $v2 -eq 'C:\X;%TEMP%\Y' -and
        $kind1 -eq 'String' -and $kind2 -eq 'String') "PATH on HKCU\$pk (kind $kind1, '$v1' then '$v2')"

    $reg = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($pk)
    $reg.SetValue('Path', '%USERPROFILE%\bin', [Microsoft.Win32.RegistryValueKind]::ExpandString)
    $reg.Close()
    $null = Set-UserPathEntry $k 'D:\Z' $false
    $reg = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($pk)
    $v3 = $reg.GetValue('Path', '', 'DoNotExpandEnvironmentNames'); $kind3 = $reg.GetValueKind('Path'); $reg.Close()
    Report 'U13' ($v3 -eq '%USERPROFILE%\bin;D:\Z' -and $kind3 -eq 'ExpandString') "REG_EXPAND_SZ stays and %VAR% is not expanded ('$v3', $kind3)"

    # ---- U14: the test key hook accepts only keys below Software\WinUnionFs-Test ----
    $refused = 0
    foreach ($bk in @('Environment', 'Software\Other', 'Software\WinUnionFs-Test\..\..\Environment')) {
        $env:WINUNIONFS_INSTALL_TEST_PATH_KEY = $bk
        try { $null = Get-PathKey } catch { $refused++ } finally { Remove-Item Env:\WINUNIONFS_INSTALL_TEST_PATH_KEY }
    }
    Report 'U14' ($refused -eq 3) "the PATH test hook refuses other keys ($refused of 3)"

    # ---- U15: install folder checks ----
    $m = '.winunionfs-install.json'
    $foreign = Join-Path $Work 'foreign'; New-Item -ItemType Directory -Force $foreign | Out-Null
    Set-Content -LiteralPath (Join-Path $foreign 'mine.txt') -Value 'x'
    $empty = Join-Path $Work 'empty dir'; New-Item -ItemType Directory -Force $empty | Out-Null
    $own = Join-Path $Work 'own'; New-Item -ItemType Directory -Force $own | Out-Null
    Set-Content -LiteralPath (Join-Path $own $m) -Value '{"installer":"WinUnionFs install.ps1","format":1,"version":"0.1.0","files":["winunionfs.exe"]}'
    Set-Content -LiteralPath (Join-Path $own 'winunionfs.exe') -Value 'x'
    $fake = Join-Path $Work 'fake'; New-Item -ItemType Directory -Force $fake | Out-Null
    Set-Content -LiteralPath (Join-Path $fake $m) -Value '{"installer":"WinUnionFs install.ps1","files":["..\\evil.txt"]}'
    $aFile = Join-Path $Work 'a-file.txt'; Set-Content -LiteralPath $aFile -Value 'x'
    $sysDrive = [IO.Path]::GetPathRoot([Environment]::GetFolderPath('Windows'))
    $winDir = [Environment]::GetFolderPath('Windows')
    $profileDir = [Environment]::GetFolderPath('UserProfile')
    $refuse = @(
        'relative\dir', 'C:dir', $sysDrive, $sysDrive.TrimEnd('\'), $winDir,
        (Join-Path $winDir 'System32\WinUnionFs'),
        $profileDir, ($profileDir + '\'),
        [Environment]::GetFolderPath('LocalApplicationData'), (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Programs'),
        [IO.Path]::GetTempPath(), $foreign, $fake, $aFile
    )
    $allow = @((Join-Path $Work 'new dir'), $empty, $own)
    $wrong = @()
    foreach ($d in $refuse) { if (-not (Get-InstallDirProblem $d $m $false)) { $wrong += "allowed: $d" } }
    foreach ($d in $allow) { $p = Get-InstallDirProblem $d $m $false; if ($p) { $wrong += "refused: $d ($p)" } }
    if (Get-InstallDirProblem $foreign $m $true) { $wrong += 'refused with -Force: foreign' }
    if (-not (Get-InstallDirProblem $sysDrive $m $true)) { $wrong += 'allowed with -Force: drive root' }
    Report 'U15' ($wrong.Count -eq 0) "install folder rules ($($refuse.Count) refused, $($allow.Count) allowed) $($wrong -join '; ')"

    # ---- U16: other path forms reach a protected folder; all are refused, also with -Force ----
    # A junction in a parent (to a scratch folder here: any link in the path is refused).
    $real = Join-Path $Work 'real'; New-Item -ItemType Directory -Force (Join-Path $real 'sub') | Out-Null
    $jp = Join-Path $Work 'jp'
    if ((Get-EntryKind $jp) -ne 'none') { [IO.Directory]::Delete($jp, $false) }
    $null = New-Item -ItemType Junction -Path $jp -Target $real; $junctions += $jp
    # A folder that other accounts may change (like a new folder below C:\).
    $open = Join-Path $Work 'open'; New-Item -ItemType Directory -Force $open | Out-Null
    Grant-UsersWrite $open
    $sysLetter = $sysDrive.Substring(0, 1)
    $refuse2 = @(
        ('\\?\' + $profileDir), ('\\?\' + $winDir), ('\\.\' + $profileDir), ('\\.\' + $winDir),
        ('\\?\' + (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Programs')),
        ('\\127.0.0.1\' + $sysLetter + '$' + $profileDir.Substring(2)), ('\\localhost\' + $sysLetter + '$\Windows'),
        (Join-Path $Work 'a;b'), (Join-Path $Work '%TEMP%x'), ($sysDrive + 'PROGRA~1\WinUnionFs'), (Join-Path $Work 'x:y'),
        (Join-Path $jp 'sub'), (Join-Path $jp 'new'), $open, (Join-Path $open 'new\dir')
    )
    $wrong = @()
    foreach ($d in $refuse2) {
        foreach ($f in @($false, $true)) {
            $p = ''
            try { $p = Get-InstallDirProblem $d $m $f } catch { $p = '' ; $wrong += "error ($f): $d $($_.Exception.Message)"; continue }
            if (-not $p) { $wrong += "allowed (Force=$f): $d" }
        }
    }
    Report 'U16' ($wrong.Count -eq 0) "\\?\, \\.\, UNC, ';', '%', 8.3 name, ':', a junction in the path and folders others may change are refused, also with -Force ($($refuse2.Count) forms) $($wrong -join '; ')"

    # ---- U17: Open-VerifiedFile keeps the file from change until it is closed ----
    $vf = Join-Path $Work 'setup.msi'
    [IO.File]::WriteAllText($vf, 'pretend setup')
    $vh = (Get-FileHash -LiteralPath $vf -Algorithm SHA256).Hash
    $okU17 = $true; $notes = @()
    $s = Open-VerifiedFile $vf $vh
    try {
        try { [IO.File]::WriteAllText($vf, 'swapped'); $okU17 = $false; $notes += 'write possible' } catch { $null = $_ }
        try { [IO.File]::Move($vf, "$vf.x"); $okU17 = $false; $notes += 'rename possible' } catch { $null = $_ }
        try { [IO.File]::Delete($vf); if (-not (Test-Path -LiteralPath $vf)) { $okU17 = $false; $notes += 'delete possible' } } catch { $null = $_ }
        try { $r = [IO.File]::Open($vf, 'Open', 'Read', 'Read'); $r.Dispose() } catch { $okU17 = $false; $notes += 'a reader is blocked' }
    } finally { $s.Dispose() }
    try { $null = Open-VerifiedFile $vf ('0' * 64); $okU17 = $false; $notes += 'wrong hash accepted' } catch { $null = $_ }
    try { [IO.File]::WriteAllText($vf, 'free again') } catch { $okU17 = $false; $notes += 'still locked after a wrong hash' }
    Report 'U17' $okU17 "the checked WinFsp setup cannot be changed, renamed or deleted until msiexec ends; others can read it $($notes -join ', ')"

    # ---- U18: Remove-OwnEntry removes a link or a hard link, never what it points to ----
    $rt = Join-Path $Work 'rm'; New-Item -ItemType Directory -Force (Join-Path $rt 'target') | Out-Null
    Set-Content -LiteralPath (Join-Path $rt 'target\keep.txt') -Value 'keep'
    Set-Content -LiteralPath (Join-Path $rt 'victim.txt') -Value 'victim'
    $null = New-Item -ItemType Junction -Path (Join-Path $rt 'j') -Target (Join-Path $rt 'target'); $junctions += (Join-Path $rt 'j')
    $null = New-Item -ItemType HardLink -Path (Join-Path $rt 'h') -Target (Join-Path $rt 'victim.txt')
    $r1 = Remove-OwnEntry (Join-Path $rt 'j'); $r2 = Remove-OwnEntry (Join-Path $rt 'h')
    $dirRefused = $false; try { $null = Remove-OwnEntry (Join-Path $rt 'target') } catch { $dirRefused = $true }
    Report 'U18' ($r1 -and $r2 -and $dirRefused -and (Test-Path -LiteralPath (Join-Path $rt 'target\keep.txt')) -and
        (Get-Content -LiteralPath (Join-Path $rt 'victim.txt')) -eq 'victim' -and (Get-EntryKind (Join-Path $rt 'j')) -eq 'none') 'Remove-OwnEntry: junction and hard link go, their targets stay, a real folder is refused'
} catch {
    Report 'U0' $false "unexpected error: $($_.Exception.Message) at line $($_.InvocationInfo.ScriptLineNumber)"
} finally {
    # Junctions go first, as links only, so that no later recursive delete can follow them.
    foreach ($j in $junctions) { try { if (Test-Path -LiteralPath $j) { [IO.Directory]::Delete($j, $false) } } catch { Write-Host "note: could not remove the junction $j" } }
    try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($testKey, $false) } catch { Write-Host "note: could not remove HKCU\$testKey" }
    $rootKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($testKeyRoot)
    if ($rootKey) {
        $n = $rootKey.SubKeyCount + $rootKey.ValueCount; $rootKey.Close()
        if ($n -eq 0) { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKey($testKeyRoot, $false) }
    }
}
if ($script:failed -gt 0) { exit 1 }
exit 0
