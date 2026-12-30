# Grok port runner for Scorpions CUDA.
#
# Usage from the repo root:
#   powershell -ExecutionPolicy Bypass -File .\tools\run-grok-port.ps1 -Stage tx_detach
#
# Reads tools\grok-port-<stage>-prompt.txt, asks Grok (headless cursor-agent)
# to output the complete Zig file, and writes the result to
#   tools\drafts\<stage>.zig
# without touching src\. The caller reviews the draft before any commit.
#
# -Stage picks which stage to port (tx_detach | tx_fwsec | tx_portal | tx_booter).

param(
    [Parameter(Mandatory=$true)][string]$Stage
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$repo    = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$prompt  = Join-Path $repo "tools\grok-port-$Stage-prompt.txt"
$draftsDir = Join-Path $repo 'tools\drafts'
if (-not (Test-Path $draftsDir)) { New-Item -ItemType Directory -Path $draftsDir -Force | Out-Null }
$rawJson = Join-Path $draftsDir "$Stage.json"
$draftZig = Join-Path $draftsDir "$Stage.zig"

if (-not (Test-Path $prompt)) { throw "No port prompt at $prompt" }

$agentRoot = Join-Path $env:APPDATA 'Cursor\User\globalStorage\anysphere.cursor-agent-worker\agent-cli\.local\share\cursor-agent\versions'
$grok = $null
if (Test-Path $agentRoot) {
    $grok = (Get-ChildItem -Path $agentRoot -Filter 'cursor-agent.cmd' -Recurse -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1).FullName
}
if (-not $grok -or -not (Test-Path $grok)) {
    throw "Headless cursor-agent.cmd not found under $agentRoot. Open Cursor once (or run 'cursor-agent login') to install it, then retry."
}
Write-Host "Grok CLI: $grok"

$text = Get-Content $prompt -Raw
Write-Host "Prompt:   $prompt ($($text.Length) chars)"
Write-Host "Stage:    $Stage"
Write-Host "Running Grok (ask mode, model grok-4.7-high) - the file may take several minutes..."

$text | & $grok `
    --print `
    --mode ask `
    --output-format json `
    --model grok-4.7-high `
    --trust `
    | Out-File -Encoding utf8 $rawJson

if (-not (Test-Path $rawJson) -or ((Get-Item $rawJson).Length -lt 100)) {
    throw "Grok produced no output. See $rawJson."
}

$json = Get-Content $rawJson -Raw | ConvertFrom-Json
if ($json.is_error) { Write-Warning "Grok reported is_error=true" }

$content = if ($json.result) { $json.result } else { ($json | ConvertTo-Json -Depth 6) }

# Strip common wrappers Grok sometimes adds even when told not to.
$content = $content -replace '(?s)^\s*```(zig|rust)?\s*\r?\n', ''
$content = $content -replace '(?s)\r?\n```\s*$', ''

$content | Out-File -Encoding utf8 $draftZig

$size = (Get-Item $draftZig).Length
Write-Host ""
Write-Host "Draft:    $draftZig ($size bytes)"
Write-Host "Raw JSON: $rawJson"
Write-Host ""
if ($content -match '^//\s*PORT-FAILED:') {
    Write-Warning "Grok refused the port. Inspect the draft."
} else {
    Write-Host "Nothing has been copied into src\. Review the draft, diff it against src\$Stage.zig, then decide whether to replace."
}
