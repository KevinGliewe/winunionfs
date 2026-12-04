# licenses.ps1 - makes or checks THIRD-PARTY-LICENSES.txt, the licence notices of the code of
# other projects in winunionfs.exe.
#
# Usage:
#   pwsh -NoProfile -File tools\licenses.ps1            write THIRD-PARTY-LICENSES.txt (repository root)
#   pwsh -NoProfile -File tools\licenses.ps1 -Check     only compare: exit code 1 when the file is
#                                                       missing or not the same as a new one
#   pwsh -NoProfile -File tools\licenses.ps1 -Check -File D:\x\copy.txt   check another file (tests)
#   pwsh -NoProfile -File tools\licenses.ps1 -Metadata D:\x\meta.json     read the output of
#                                                       "cargo metadata" from a file (tests)
#   pwsh -NoProfile -File tools\licenses.ps1 -ToolchainFile D:\x\rust-toolchain.toml   read the
#                                                       Rust version from another file (tests)
#
# It needs PowerShell 7 (pwsh). In Windows PowerShell 5.1 it stops with a message that says so.
#
# Why: winunionfs.exe is statically linked with Rust crates (libraries) under MIT, Apache-2.0
# and similar licences. These licences ask that copies of the program come with the copyright
# and licence notices. tools\package.ps1 puts this file into the release zip, and git tracks it,
# so that the source has the notices too.
#
# What is in the file:
#   - a fixed part for the Rust standard library (it is linked into every Rust program): the
#     notices of std itself, of the files in it with other licences (for example the Unicode
#     tables of core), and of the crates from crates.io that std links (hashbrown,
#     rustc-demangle, cfg-if, windows-link). It was checked by hand against the notice file
#     share/doc/rust/COPYRIGHT-library.html of the Rust toolchain in rust-toolchain.toml. The
#     licence texts of this part are in tools\licenses-std (copies of share/doc/rust/licenses
#     of the same toolchain). When rust-toolchain.toml names another Rust version, the script
#     stops, so that this part is checked again (see $StdCheckedFor);
#   - every crate that the package winunionfs reaches through normal dependencies for the
#     target x86_64-pc-windows-msvc ("cargo metadata --locked --filter-platform ..."). Build
#     and dev dependencies are left out: they are not linked into the program. Proc-macro
#     crates (they run in the compiler) and their dependencies stay in the list;
#   - for each crate: name, version, licence expression, repository, and the full text of each
#     licence, copying, notice and copyright file at the top level of its package folder.
#     A text that several crates have is stored once, with the list of its crates.
# A crate without such a file stops the script with a clear message, unless the list
# $NoLicenseFile below has an entry for it that says where its notice comes from.
#
# The output is the same on every machine: crates and texts are sorted (ordinal), there is no
# path and no date in it, line ends are LF, and the encoding is UTF-8 without BOM. A text is
# taken byte for byte from the crate, with two changes: CRLF becomes LF, and a missing line end
# at the end is added. .gitattributes keeps git from changing the file on checkout.
#
# Needs cargo (the toolchain of tools\local-env.ps1 when that file exists) and the crate
# sources (cargo downloads them when they are missing).
#
# @relation(REQ-REL-01, scope=file)
param(
    [switch]$Check,
    [string]$File,
    [string]$Metadata,
    [string]$ToolchainFile
)

# ConvertFrom-Json -AsHashtable and other parts need PowerShell 7. Without this check, Windows
# PowerShell 5.1 stops with an unclear error.
if ($PSVersionTable.PSVersion.Major -lt 7) {
    Write-Host 'licenses: FAIL: this script needs PowerShell 7 (pwsh). Run it with: pwsh -NoProfile -File tools\licenses.ps1'
    exit 1
}

. (Join-Path $PSScriptRoot 'common.ps1')
Set-StrictMode -Version 3.0

$Target = 'x86_64-pc-windows-msvc'
$RootPackage = 'winunionfs'
if (-not $File) { $File = Join-Path $RepoRoot 'THIRD-PARTY-LICENSES.txt' }
if (-not $ToolchainFile) { $ToolchainFile = Join-Path $RepoRoot 'rust-toolchain.toml' }

# Crates whose package has no licence file. Each entry says where the notice comes from; the
# text goes into the file. The key is "name version", so that a new version must be looked at
# again. When such a crate has licence files after all, they are taken too.
$NoLicenseFile = [ordered]@{
    # winfsp (the Rust bindings of WinFsp, project winfsp-rs): no licence file in the package.
    # Its Cargo.toml says GPL-3.0, and its README.md (section "Legal") says that winfsp-rs is
    # under the GNU General Public License version 3. WinUnionFs has the same licence, so the
    # full text is the file LICENSE of WinUnionFs.
    'winfsp 0.13.2+winfsp-2.1'     = ('The package has no licence file. Its Cargo.toml says GPL-3.0, and its README.md ' +
        '(section "Legal") says that winfsp-rs is under the GNU General Public License version 3. ' +
        'The full text of that licence is the file LICENSE that comes with this file (WinUnionFs has the ' +
        'same licence). The README.md also names WinFsp: Copyright (C) Bill Zissimopoulos, ' +
        'https://github.com/winfsp/winfsp.')
    # winfsp-sys (the raw bindings, the same project winfsp-rs): no licence file in the
    # package, and no licence text in its README.md. Its Cargo.toml says GPL-3.0.
    'winfsp-sys 0.12.1+winfsp-2.1' = ('The package has no licence file. Its Cargo.toml says GPL-3.0. It is part of the ' +
        'same project as the crate winfsp (winfsp-rs, see there). The full text of that licence is the ' +
        'file LICENSE that comes with this file (WinUnionFs has the same licence). Its build script makes ' +
        'the bindings from the headers of the installed WinFsp (GPLv3 with a FLOSS exception, Copyright (C) ' +
        'Bill Zissimopoulos, https://github.com/winfsp/winfsp).')
}

# Names of the files that are taken: LICENSE*, LICENCE*, UNLICENSE*, COPYING*, NOTICE*,
# COPYRIGHT* (any case), at the top level of the package folder.
$LicenseFilePattern = '^((un)?licen[cs]e|copying|notice|copyright)'
# Without case, and the same in every culture: with a culture-aware compare (for example
# tr-TR), "LICENSE" does not match "licen", because I is then not the upper case of i.
$LicenseFileRegex = [regex]::new($LicenseFilePattern, [Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant')

# The fixed part for the Rust standard library. It was checked by hand for this Rust version
# and the target above, against share/doc/rust/COPYRIGHT-library.html of that toolchain (the
# notice file of the Rust project for the standard library; it also lists the licence texts
# of the crates). The versions of the crates are the ones in the .rlib files of the toolchain
# (lib/rustlib/<target>/lib). Parts that are only for other targets (for example a file for
# Fuchsia) are left out. When rust-toolchain.toml names another version, the script stops:
# check this part again against the new toolchain, update $StdPart and the files in
# tools\licenses-std (copies of share/doc/rust/licenses), and then $StdCheckedFor.
$StdCheckedFor = '1.100.1'
# The licence texts of part 1: the key in $StdPart, and the file in tools\licenses-std.
$StdTexts = [ordered]@{
    MIT       = 'MIT.txt'
    APACHE    = 'Apache-2.0.txt'
    LLVM      = 'LLVM-exception.txt'
    UNICODE   = 'Unicode-3.0.txt'
}
# {MIT}, {APACHE}, {LLVM} and {UNICODE} become the numbers of these texts in part 3.
$StdPart = @(
    'The Rust compiler links its standard library into every program, so winunionfs.exe'
    'contains it. This part was checked by hand for Rust {VERSION} (rust-toolchain.toml) and the'
    'target {TARGET}, against the notice file of the Rust project for the'
    'standard library: share/doc/rust/COPYRIGHT-library.html in the Rust toolchain. That file'
    'has the full list; parts that are only for other targets are left out here.'
    ''
    'The standard library (std, core, alloc and the other crates of the folder library in'
    'rust-lang/rust that it links, such as compiler_builtins and std_detect):'
    '  licence:    MIT OR Apache-2.0'
    '  copyright:  The Rust Project Developers (see https://thanks.rust-lang.org)'
    '  repository: https://github.com/rust-lang/rust'
    ''
    'Parts of it with other or more notices:'
    '  library/core/src/unicode (the Unicode tables of core)'
    '    licence:    Unicode-3.0'
    '    copyright:  1991-2024 Unicode, Inc'
    '  code that came from LLVM (COPYRIGHT-library.html names no path for it)'
    '    licence:    Apache-2.0 WITH LLVM-exception AND (Apache-2.0 OR MIT)'
    '    copyright:  2003-2019 University of Illinois at Urbana-Champaign'
    '                The Rust Project Developers (see https://thanks.rust-lang.org)'
    '  library/backtrace'
    '    licence:    Apache-2.0 OR MIT'
    '    copyright:  2014 Alex Crichton'
    '                The Rust Project Developers (see https://thanks.rust-lang.org)'
    '  library/std/src/sync/mpmc'
    '    licence:    Apache-2.0 OR MIT'
    '    copyright:  2019 The Crossbeam Project Developers'
    '                The Rust Project Developers (see https://thanks.rust-lang.org)'
    ''
    'Crates from crates.io that the standard library links for this target:'
    '  hashbrown 0.17.1'
    '    licence:    MIT OR Apache-2.0'
    "    copyright:  Copyright (c) 2016 Amanieu d'Antras"
    '    repository: https://crates.io/crates/hashbrown/0.17.1'
    '  rustc-demangle 0.1.28'
    '    licence:    MIT/Apache-2.0'
    '    copyright:  Copyright (c) 2014 Alex Crichton'
    '    repository: https://crates.io/crates/rustc-demangle/0.1.28'
    '  cfg-if 1.0.4'
    '    licence:    MIT OR Apache-2.0'
    '    copyright:  Copyright (c) 2014 Alex Crichton'
    '    repository: https://crates.io/crates/cfg-if/1.0.4'
    '  windows-link 0.2.1'
    '    licence:    MIT OR Apache-2.0'
    '    copyright:  Copyright (c) Microsoft Corporation.'
    '    repository: https://crates.io/crates/windows-link/0.2.1'
    ''
    'The licence texts are in part 3: MIT -> text {MIT}, Apache-2.0 -> text {APACHE},'
    'LLVM-exception -> text {LLVM}, Unicode-3.0 -> text {UNICODE}. Text {MIT} has a place'
    'for the copyright line; for each entry above, its copyright lines go there.'
)

function Compare-Ordinal([string]$A, [string]$B) { return [string]::CompareOrdinal($A, $B) }

# Compares two crate versions: as semantic versions when both are, else ordinal.
function Compare-CrateVersion([string]$A, [string]$B) {
    $va = $null; $vb = $null
    if ([System.Management.Automation.SemanticVersion]::TryParse($A, [ref]$va) -and
        [System.Management.Automation.SemanticVersion]::TryParse($B, [ref]$vb)) {
        $c = $va.CompareTo($vb)
        if ($c -ne 0) { return $c }
    }
    return [string]::CompareOrdinal($A, $B)
}

# The output of "cargo metadata" as a hashtable.
function Get-CargoMetadata {
    if ($Metadata) {
        $json = [IO.File]::ReadAllText($Metadata, [Text.UTF8Encoding]::new($false))
    } else {
        Assert-Cargo
        # cargo writes UTF-8; paths of the crates may have letters outside ASCII.
        $oldEnc = [Console]::OutputEncoding
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        try {
            $out = & cargo metadata --locked --format-version 1 --filter-platform $Target --manifest-path (Join-Path $RepoRoot 'Cargo.toml')
            $code = $LASTEXITCODE
        } finally { [Console]::OutputEncoding = $oldEnc }
        if ($code -ne 0) { throw "cargo metadata failed (exit code $code)" }
        $json = $out -join "`n"
    }
    return ($json | ConvertFrom-Json -AsHashtable -Depth 200)
}

# The crates (packages) that the root package reaches through normal dependencies. Returns the
# package records, without the root and without other packages of the workspace.
function Get-LinkedCrates($Meta) {
    $byId = @{}
    foreach ($p in $Meta['packages']) { $byId[$p['id']] = $p }
    $members = @($Meta['workspace_members'])
    $roots = @($Meta['packages'] | Where-Object { $_['name'] -ceq $RootPackage -and $members -contains $_['id'] })
    if ($roots.Count -ne 1) { throw "cargo metadata: the workspace has $($roots.Count) packages named $RootPackage, expected 1" }
    $nodes = @{}
    foreach ($n in $Meta['resolve']['nodes']) { $nodes[$n['id']] = $n }
    $seen = @{}
    $queue = [System.Collections.Generic.Queue[string]]::new()
    $queue.Enqueue($roots[0]['id'])
    $seen[$roots[0]['id']] = $true
    while ($queue.Count -gt 0) {
        $id = $queue.Dequeue()
        $node = $nodes[$id]
        if ($null -eq $node) { throw "cargo metadata: no resolve node for $id" }
        foreach ($d in @($node['deps'])) {
            # A dependency kind of $null is a normal dependency ("dev" and "build" are not).
            $normal = @(@($d['dep_kinds']) | Where-Object { $null -eq $_['kind'] }).Count -gt 0
            if ($normal -and -not $seen.ContainsKey($d['pkg'])) {
                $seen[$d['pkg']] = $true
                $queue.Enqueue($d['pkg'])
            }
        }
    }
    $crates = [System.Collections.Generic.List[object]]::new()
    foreach ($id in $seen.Keys) {
        if ($members -contains $id) { continue }
        $p = $byId[$id]
        if ($null -eq $p) { throw "cargo metadata: no package for $id" }
        $crates.Add($p)
    }
    $crates.Sort([Comparison[object]] {
            param($a, $b)
            $c = Compare-Ordinal $a['name'] $b['name']
            if ($c -ne 0) { return $c }
            return Compare-CrateVersion $a['version'] $b['version']
        })
    return , $crates
}

# Reads a licence file: UTF-8 (an invalid byte stops the script), a BOM at the start removed,
# CRLF made LF, a line end at the end.
function Read-LicenseText([string]$Path, [string]$What) {
    $bytes = [IO.File]::ReadAllBytes($Path)
    $start = 0
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $start = 3 }
    try {
        $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes, $start, $bytes.Length - $start)
    } catch {
        throw "$What is not valid UTF-8 text, so it cannot be copied byte for byte. Add a note for this crate."
    }
    $text = $text.Replace("`r`n", "`n")
    if ($text.Length -eq 0) { throw "$What is empty." }
    if (-not $text.EndsWith("`n")) { $text += "`n" }
    return $text
}

# Makes the full text of THIRD-PARTY-LICENSES.txt.
function New-LicenseText {
    $meta = Get-CargoMetadata
    $crates = Get-LinkedCrates $meta
    # The texts: text -> number; and per text the list of "crate version (file)".
    $textIds = [System.Collections.Generic.Dictionary[string, int]]::new([StringComparer]::Ordinal)
    $texts = [System.Collections.Generic.List[string]]::new()
    $users = [System.Collections.Generic.List[object]]::new()
    $entries = [System.Collections.Generic.List[string]]::new()
    $usedNotes = @{}
    $problems = [System.Collections.Generic.List[string]]::new()

    # Part 1 is checked for one Rust version only.
    if (-not (Test-Path -LiteralPath $ToolchainFile -PathType Leaf)) { throw "$ToolchainFile is missing; it names the Rust version." }
    $chan = [regex]::Match([IO.File]::ReadAllText($ToolchainFile), '(?m)^\s*channel\s*=\s*"([^"]+)"')
    $rust = if ($chan.Success) { $chan.Groups[1].Value } else { '(no channel)' }
    if (-not [string]::Equals($rust, $StdCheckedFor, [StringComparison]::Ordinal)) {
        $problems.Add("rust-toolchain.toml names Rust $rust, but part 1 (the Rust standard library) was checked for Rust $StdCheckedFor. Check `$StdPart of tools\licenses.ps1 and the files in tools\licenses-std again against share/doc/rust/COPYRIGHT-library.html and share/doc/rust/licenses of the new toolchain, then set `$StdCheckedFor to $rust.")
    }
    # The licence texts of part 1 come first in part 3.
    $stdIds = @{}
    foreach ($k in $StdTexts.Keys) {
        $n = $StdTexts[$k]
        $t = Read-LicenseText (Join-Path $PSScriptRoot "licenses-std\$n") "the file tools\licenses-std\$n"
        $id = 0
        if (-not $textIds.TryGetValue($t, [ref]$id)) {
            $texts.Add($t)
            $users.Add([System.Collections.Generic.List[string]]::new())
            $id = $texts.Count
            $textIds[$t] = $id
        }
        $users[$id - 1].Add("Rust standard library, part 1 ($n of the Rust toolchain)")
        $stdIds[$k] = $id
    }

    foreach ($c in $crates) {
        $key = "$($c['name']) $($c['version'])"
        $dir = Split-Path -Parent $c['manifest_path']
        $names = @(Get-ChildItem -LiteralPath $dir -File -Force | Where-Object { $LicenseFileRegex.IsMatch($_.Name) } | ForEach-Object { $_.Name })
        [Array]::Sort($names, [StringComparer]::Ordinal)
        $note = $null
        if ($NoLicenseFile.Contains($key)) { $note = $NoLicenseFile[$key]; $usedNotes[$key] = $true }
        if ($names.Count -eq 0 -and -not $note) {
            $problems.Add("crate $key has no licence, copying, notice or copyright file at the top level of its package, and the list `$NoLicenseFile of tools\licenses.ps1 has no entry for it. Find its licence notice and add an entry that says where it comes from.")
            continue
        }
        $lic = $c['license']
        if (-not $lic) { $lic = if ($c['license_file']) { "not given (Cargo.toml names the file $($c['license_file']))" } else { 'not given' } }
        $repo = $c['repository']
        if (-not $repo) { $repo = 'not given' }
        $lines = @("crate: $key", "  licence:    $lic", "  repository: $repo")
        if ($names.Count -eq 0) {
            $lines += '  files:      none in the package'
        } else {
            $first = $true
            foreach ($n in $names) {
                $t = Read-LicenseText (Join-Path $dir $n) "the file $n of crate $key"
                $id = 0
                if (-not $textIds.TryGetValue($t, [ref]$id)) {
                    $texts.Add($t)
                    $users.Add([System.Collections.Generic.List[string]]::new())
                    $id = $texts.Count
                    $textIds[$t] = $id
                }
                $users[$id - 1].Add("$key ($n)")
                $label = if ($first) { '  files:      ' } else { '              ' }
                $lines += "$label$n -> text $id"
                $first = $false
            }
        }
        if ($note) {
            # The note, wrapped after at most 76 characters of text per line.
            $wrapped = @()
            $line = ''
            foreach ($w in ($note -split ' ')) {
                if ($line -and ($line.Length + 1 + $w.Length) -gt 76) { $wrapped += $line; $line = $w }
                elseif ($line) { $line = "$line $w" } else { $line = $w }
            }
            $wrapped += $line
            for ($i = 0; $i -lt $wrapped.Count; $i++) {
                $label = if ($i -eq 0) { '  note:       ' } else { ' ' * 14 }
                $lines += "$label$($wrapped[$i])"
            }
        }
        $entries.Add(($lines -join "`n"))
    }
    foreach ($k in $NoLicenseFile.Keys) {
        if (-not $usedNotes.ContainsKey($k)) {
            $problems.Add("the list `$NoLicenseFile of tools\licenses.ps1 has an entry for '$k', but the program does not use that crate (version). Remove or update the entry.")
        }
    }
    if ($problems.Count -gt 0) { throw ($problems -join "`n") }

    $sep = '=' * 78
    $out = [System.Collections.Generic.List[string]]::new()
    $out.Add('THIRD-PARTY-LICENSES.txt - licence notices of the code of other projects in winunionfs.exe')
    $out.Add('')
    $out.Add('WinUnionFs is under the GNU General Public License version 3 (the file LICENSE).')
    $out.Add('The program winunionfs.exe also contains code of the Rust standard library and of')
    $out.Add('the Rust crates (libraries) in part 2. Their licences ask that each copy of the')
    $out.Add('program comes with their copyright and licence notices. This file holds them.')
    $out.Add('')
    $out.Add('WinFsp itself (its driver and winfsp-x64.dll) is not part of the release zip; the')
    $out.Add('WinFsp setup installs it, with its own licence.')
    $out.Add('')
    $out.Add('tools/licenses.ps1 makes this file from Cargo.lock: every crate that the package')
    $out.Add("winunionfs reaches through normal dependencies for the target $Target.")
    $out.Add('Do not change this file by hand; run the script again.')
    $out.Add('')
    $out.Add('  Part 1: the Rust standard library')
    $out.Add("  Part 2: the crates ($($entries.Count))")
    $out.Add("  Part 3: the licence texts ($($texts.Count)); a text that several crates have is here once")
    $out.Add('')
    $out.Add($sep)
    $out.Add('PART 1: THE RUST STANDARD LIBRARY')
    $out.Add($sep)
    $out.Add('')
    foreach ($l in $StdPart) {
        $l = $l.Replace('{VERSION}', $StdCheckedFor).Replace('{TARGET}', $Target)
        foreach ($k in $StdTexts.Keys) { $l = $l.Replace("{$k}", [string]$stdIds[$k]) }
        $out.Add($l)
    }
    $out.Add('')
    $out.Add($sep)
    $out.Add('PART 2: THE CRATES')
    $out.Add($sep)
    foreach ($e in $entries) { $out.Add(''); $out.Add($e) }
    $out.Add('')
    $out.Add($sep)
    $out.Add('PART 3: THE LICENCE TEXTS')
    $out.Add($sep)
    for ($i = 0; $i -lt $texts.Count; $i++) {
        $out.Add('')
        $out.Add('-' * 78)
        $out.Add("text $($i + 1), used by:")
        foreach ($u in $users[$i]) { $out.Add("  $u") }
        $out.Add('-' * 78)
        # The text ends with a line end; the join below adds the next one.
        $out.Add($texts[$i].Substring(0, $texts[$i].Length - 1))
    }
    return (($out -join "`n") + "`n")
}

# The crate lines ("crate: name version") of a text.
function Get-CrateLines([string]$Text) {
    return @([regex]::Matches($Text, '(?m)^crate: (\S+ \S+)$') | ForEach-Object { $_.Groups[1].Value })
}

try {
    $text = New-LicenseText
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($text)
    $shown = if ([string]::Equals([IO.Path]::GetFullPath($File), (Join-Path $RepoRoot 'THIRD-PARTY-LICENSES.txt'), [StringComparison]::OrdinalIgnoreCase)) { 'THIRD-PARTY-LICENSES.txt' } else { $File }
    if ($Check) {
        if (-not (Test-Path -LiteralPath $File -PathType Leaf)) {
            Write-Host "licenses: FAIL: $shown is missing. Make it with: pwsh -NoProfile -File tools\licenses.ps1"
            exit 1
        }
        $have = [IO.File]::ReadAllBytes($File)
        if ([Linq.Enumerable]::SequenceEqual($have, $bytes)) {
            Write-Host "licenses: $shown is up to date ($((Get-CrateLines $text).Count) crates)"
            exit 0
        }
        Write-Host "licenses: FAIL: $shown is not the same as a new one. Make it again with: pwsh -NoProfile -File tools\licenses.ps1"
        # The details below compare the text without a BOM and without CR characters (each is
        # named on its own line), with an ordinal compare (a culture-aware compare ignores some
        # characters, for example U+FEFF).
        $haveText = [Text.UTF8Encoding]::new($false).GetString($have)
        if ($have.Length -ge 3 -and $have[0] -eq 0xEF -and $have[1] -eq 0xBB -and $have[2] -eq 0xBF) {
            Write-Host '  the file starts with a UTF-8 BOM; it must be UTF-8 without BOM'
            $haveText = $haveText.Substring(1)
        }
        if ($haveText.Contains("`r")) {
            Write-Host '  the file has CR characters (CRLF line ends?); it must have LF line ends only'
            $haveText = $haveText.Replace("`r", '')
        }
        $want = Get-CrateLines $text
        $got = Get-CrateLines $haveText
        $gotSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$got, [StringComparer]::Ordinal)
        $wantSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$want, [StringComparer]::Ordinal)
        $missing = @($want | Where-Object { -not $gotSet.Contains($_) })
        $extra = @($got | Where-Object { -not $wantSet.Contains($_) })
        if ($missing.Count) { Write-Host "  crates missing in the file: $($missing -join ', ')" }
        if ($extra.Count) { Write-Host "  crates in the file that the program does not use: $($extra -join ', ')" }
        $a = $haveText.Split("`n"); $b = $text.Split("`n")
        for ($i = 0; $i -lt [Math]::Max($a.Count, $b.Count); $i++) {
            $x = if ($i -lt $a.Count) { $a[$i] } else { '<end of file>' }
            $y = if ($i -lt $b.Count) { $b[$i] } else { '<end of file>' }
            if (-not [string]::Equals($x, $y, [StringComparison]::Ordinal)) {
                Write-Host "  first difference in line $($i + 1):"
                Write-Host "    file: $x"
                Write-Host "    new:  $y"
                break
            }
        }
        exit 1
    }
    [IO.File]::WriteAllBytes($File, $bytes)
    Write-Host "licenses: wrote $shown ($((Get-CrateLines $text).Count) crates, $($bytes.Length) bytes)"
    exit 0
} catch {
    Write-Host "licenses: FAIL: $($_.Exception.Message)"
    exit 1
}
