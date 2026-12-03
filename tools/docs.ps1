<#
.SYNOPSIS
    Builds the requirements and progress pages with StrictDoc, or serves them.

.DESCRIPTION
    Without switches: exports the documents in docs\ to static HTML and JSON
    in .work\docs (html\index.html and json\index.json). The output folder is
    not under version control.

    -Serve: starts the StrictDoc web server on this computer only
    (http://127.0.0.1:5111 by default). The server has the search screen and
    can edit the documents. Stop it with Ctrl+C.

    StrictDoc runs from the virtual environment .venv in the repository root.
    Set it up once with:

        python -m venv .venv
        .venv\Scripts\python.exe -m pip install --require-hashes -r tools\strictdoc\requirements.lock.txt

.PARAMETER Serve
    Start the web server instead of the export.

.PARAMETER Port
    Port of the web server (default 5111).

.PARAMETER Watch
    With -Serve: reload the browser when a document changes on disk.

.PARAMETER Open
    After the export: open html\index.html in the default browser.

.EXAMPLE
    pwsh -NoProfile -File tools\docs.ps1
.EXAMPLE
    pwsh -NoProfile -File tools\docs.ps1 -Serve -Watch

.NOTES
    @relation(REQ-PRJ-03, scope=file)
#>
[CmdletBinding()]
param(
    [switch]$Serve,
    [int]$Port = 5111,
    [switch]$Watch,
    [switch]$Open
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$strictdoc = Join-Path $root '.venv\Scripts\strictdoc.exe'
if (-not (Test-Path $strictdoc)) {
    Write-Error ("StrictDoc is not installed in .venv. Run:`n" +
        "  python -m venv .venv`n" +
        "  .venv\Scripts\python.exe -m pip install --require-hashes -r tools\strictdoc\requirements.lock.txt")
}

$env:PYTHONUTF8 = '1'
Push-Location $root
try {
    if ($Serve) {
        $serverArgs = @('server', '.', '--host', '127.0.0.1', '--port', "$Port",
            '--output-path', '.work\docs-server')
        if ($Watch) { $serverArgs += '--watch' }
        Write-Host "StrictDoc server: http://127.0.0.1:$Port  (Ctrl+C stops it)"
        & $strictdoc @serverArgs
        exit $LASTEXITCODE
    }

    $out = Join-Path $root '.work\docs'
    $log = & $strictdoc export . --formats 'html,json' --output-dir $out 2>&1 |
        ForEach-Object { "$_" }
    $code = $LASTEXITCODE
    $problems = @($log | Where-Object { $_ -match '(?i)\b(warning|error|deprecat)' })
    if ($code -ne 0) {
        $log | Write-Host
        Write-Error "strictdoc export failed with exit code $code"
    }
    $index = Join-Path $out 'html\index.html'
    Write-Host "HTML: $index"
    Write-Host ("JSON: " + (Join-Path $out 'json\index.json'))
    if ($problems.Count -gt 0) {
        Write-Host "StrictDoc reported $($problems.Count) warning/error line(s):"
        $problems | ForEach-Object { Write-Host "  $_" }
        exit 1
    }
    Write-Host 'StrictDoc export: no warnings, no errors.'
    if ($Open) { Start-Process $index }
    exit 0
}
finally {
    Pop-Location
}
