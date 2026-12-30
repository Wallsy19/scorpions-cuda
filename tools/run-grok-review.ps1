# Grok review runner for Scorpions CUDA.
#
# From a PowerShell prompt in the repo root:
#
#   powershell -ExecutionPolicy Bypass -File .\tools\run-grok-review.ps1
#   powershell -ExecutionPolicy Bypass -File .\tools\run-grok-review.ps1 -Prompt fixes
#
# -Prompt picks tools\grok-review-<name>-prompt.txt (default: the full review,
# tools\grok-review-prompt.txt). Output goes to tools\grok-review[-<name>].md.
#
# The -ExecutionPolicy Bypass is a one-shot — nothing on the system changes.
# Or use the .cmd wrapper next to this file (double-clickable).
#
# Produces tools\grok-review.md with Grok's findings and tools\grok-review.json
# with the raw stream.

param([string]$Prompt = '')

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$repo   = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$suffix = if ($Prompt) { "-$Prompt" } else { '' }
$prompt = Join-Path $repo "tools\grok-review$suffix-prompt.txt"
$out    = Join-Path $repo "tools\grok-review$suffix.json"
$md     = Join-Path $repo "tools\grok-review$suffix.md"
if (-not (Test-Path $prompt)) { throw "No prompt file at $prompt" }

# Prefer the headless cursor-agent.cmd under %APPDATA%\Cursor — that is the
# non-interactive CLI. The grok-build.cmd under Programs\cursor\...\bin\ just
# launches Cursor.exe (the GUI) and cannot be driven from a script.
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

# ask-mode returns a JSON `result` field with the model's text answer.
# plan-mode files findings into a plan artifact and leaves stdout empty, so
# ask-mode is the one that returns usable text to a script.
$text = Get-Content $prompt -Raw
Write-Host "Prompt: $prompt ($($text.Length) chars)"
Write-Host "Running Grok (read-only ask mode, model grok-4.7-high)..."

$text | & $grok `
    --print `
    --mode ask `
    --output-format json `
    --model grok-4.7-high `
    --trust `
    | Out-File -Encoding utf8 $out

if (-not (Test-Path $out) -or ((Get-Item $out).Length -lt 100)) {
    throw "Grok produced no output. See $out."
}

$json = Get-Content $out -Raw | ConvertFrom-Json
if ($json.is_error) {
    Write-Warning "Grok reported is_error=true"
}
$report = if ($json.result) { $json.result } else { ($json | ConvertTo-Json -Depth 6) }
$report | Out-File -Encoding utf8 $md

Write-Host ""
Write-Host "Report: $md ($((Get-Item $md).Length) bytes)"
Write-Host "Raw JSON: $out"
Write-Host ""
Write-Host "Share the report back in chat so I can triage the findings."
