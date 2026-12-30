<#
.SYNOPSIS
Signs unlock.efi with the project's key. The private key is never copied here.

.PARAMETER KeyFolder
Folder that holds scorpions-rebar.key and scorpions-rebar.crt.
The key is read from that folder only. It is not written into this repository.

.EXAMPLE
.\secure-boot\sign.ps1 -KeyFolder E:\dev\scorpions-rebar-signing
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$KeyFolder
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$repo = Split-Path -Parent $here
$keyFolderFull = [IO.Path]::GetFullPath($KeyFolder)
$repoFull = [IO.Path]::GetFullPath($repo)
if ($keyFolderFull.StartsWith($repoFull, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'KeyFolder must stay outside this repository'
}

$cer = Join-Path $here 'scorpions-rebar.cer'
$key = Join-Path $keyFolderFull 'scorpions-rebar.key'
$crt = Join-Path $keyFolderFull 'scorpions-rebar.crt'
foreach ($f in $cer, $key, $crt) {
    if (-not (Test-Path -LiteralPath $f)) { throw "missing: $f" }
}

$published = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $cer
$given = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $crt
if ($given.Thumbprint -ne $published.Thumbprint) {
    throw "the key's certificate is not secure-boot\scorpions-rebar.cer"
}

$built = Join-Path $repo 'zig-out\bin\unlock.efi'
if (-not (Test-Path -LiteralPath $built)) {
    throw "missing: $built (run zig build first)"
}

function Find-Tool([string]$name, [string[]]$also) {
    foreach ($path in $also) {
        if ($path -and (Test-Path -LiteralPath $path)) { return $path }
    }
    $cmd = Get-Command $name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw "missing tool: $name"
}

$openssl = Find-Tool 'openssl.exe' @(
    "$env:ProgramFiles\Git\mingw64\bin\openssl.exe",
    "$env:ProgramFiles\Git\usr\bin\openssl.exe"
)
$kits = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
$newest = Get-ChildItem $kits -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^\d+(\.\d+){3}$' -and (Test-Path (Join-Path $_.FullName 'x64\signtool.exe')) } |
    Sort-Object { [version]$_.Name } | Select-Object -Last 1
$signtool = Find-Tool 'signtool.exe' @($(if ($newest) { Join-Path $newest.FullName 'x64\signtool.exe' }))

$outDir = Join-Path $repo 'dist'
New-Item -ItemType Directory -Force $outDir | Out-Null
$signed = Join-Path $outDir 'unlock.efi'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('unlock-sign-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $temp | Out-Null
$pfx = Join-Path $temp 'key.pfx'
try {
    & $openssl pkcs12 -export -inkey $key -in $crt -out $pfx -passout 'pass:' `
        -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1
    if ($LASTEXITCODE -ne 0) { throw 'openssl could not make a temporary signing file' }
    Copy-Item -LiteralPath $built -Destination $signed -Force
    & $signtool sign /q /fd sha256 /f $pfx $signed
    if ($LASTEXITCODE -ne 0) { throw 'signtool failed' }
} finally {
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}

$sig = Get-AuthenticodeSignature -FilePath $signed
if (-not $sig.SignerCertificate -or $sig.SignerCertificate.Thumbprint -ne $published.Thumbprint) {
    throw 'not signed with the published certificate'
}
if ($sig.Status -in @('HashMismatch', 'NotSigned', 'Incompatible', 'NotSupportedFileFormat')) {
    throw "signature: $($sig.Status)"
}

Copy-Item -LiteralPath $cer -Destination (Join-Path $outDir 'scorpions-rebar.cer') -Force
Write-Host "signed: $signed"
Write-Host 'the private key was not copied into this repository'
