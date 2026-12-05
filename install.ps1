<#
.SYNOPSIS
  Swiftwave Tweaks installer bootstrapper.

.DESCRIPTION
  Fetches signed release metadata from an approved GitHub Pages host, downloads
  the MSI, verifies its SHA-256 (computed from the actual downloaded bytes) and
  size, then installs/upgrades silently. Optionally installs the Swiftwave Tweaks
  Installer companion app (independent lifecycle) for update notifications.

  Verified path:
    - download this file to disk
    - run:  .\install.ps1 -VerifyBootstrapper
  which hash-pins install.ps1 against the published install.ps1.sha256 before
  proceeding.

  Honest security note:
    irm <url>/install.ps1 | iex  executes remote code. Prefer -VerifyBootstrapper.
    Until a detached .sig is published for latest.json, metadata authenticity
    relies on HTTPS + the MSI SHA-256 digest in metadata. When a .sig is present
    it is verified with the embedded public key below.

  No WinGet/Chocolatey/Scoop/Node/Python/Git dependencies. PS 5.1+ and PS 7+.
#>
[CmdletBinding()]
param(
  [switch]$VerifyBootstrapper,
  [switch]$NoCompanion,
  [string]$MetadataUrl = 'https://swiftwave.github.io/swiftwave-tweaks/latest.json',
  # ---- internal params for the elevated hop (do not pass manually) ----
  [string]$VerifiedMsi,
  [string]$ExpectedSha256,
  [long]$ExpectedSize = -1,
  [string]$Version
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$script:ApprovedHosts = @('swiftwave.github.io')
$script:PublicKeyXml = '<RSAKeyValue><Modulus>vwv/+wuLVKptX9kxbPDEELXUFLU8EeLIKwLrnXFgQjwfg+zCdwewAhPI0Hfn1ePj2bA0iXZK1ofxgMw0cq6J1kO00YUzWozCwCqk81n2jLdc8zGbguU3GdIFAHT9FyD58ME77mTEK26cGaH28DOD75SMnyTRsu6Yu4G8Qy9Ezge0fm3PssCGOyh5VmZzQXgKX3ss+MkJhn7by9/iC2/sFpWFqYU3Ar90Yi4LTC4b/aFA06ix0MuMUsPjYnLjDP1+xsYkIghZFiTMJ2mQ3yCQQQf2oykZuGlQP4RKOZO7Wlx4g6JPX0yfu0HUuRDermZbMDf9tKNslnKg22mYS16AiQ==</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>'

function Write-Step($m)  { Write-Host "[*] $m" -ForegroundColor Cyan }
function Write-Ok($m)    { Write-Host "[+] $m" -ForegroundColor Green }
function Write-Warn2($m) { Write-Host "[!] $m" -ForegroundColor Yellow }
function Write-Err($m)   { Write-Host "[x] $m" -ForegroundColor Red }

Write-Warn2 "This script downloads and installs software from the internet."
Write-Warn2 "If you ran this via 'irm ... | iex', prefer the verified path: save install.ps1 and run '.\install.ps1 -VerifyBootstrapper'."

function Test-ApprovedUrl([string]$url) {
  try { $u = [uri]$url } catch { return $false }
  return ($u.Scheme -eq 'https' -and $script:ApprovedHosts -contains $u.Host)
}

function Get-WebFile([string]$url, [string]$dest) {
  if (-not (Test-ApprovedUrl $url)) { throw "URL host not approved: $url" }
  try {
    Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing -MaximumRedirection 0 -ErrorAction Stop | Out-Null
  } catch {
    $resp = $_.Exception.Response
    if ($resp -and [int]$resp.StatusCode -ge 300 -and [int]$resp.StatusCode -lt 400) {
      throw "Redirect rejected (HTTP $([int]$resp.StatusCode)) for $url"
    }
    throw "Download failed for $url : $($_.Exception.Message)"
  }
}

function Test-UrlExists([string]$url) {
  if (-not (Test-ApprovedUrl $url)) { return $false }
  try {
    $r = Invoke-WebRequest -Uri $url -Method Head -UseBasicParsing -MaximumRedirection 0 -ErrorAction Stop
    return ($r.StatusCode -eq 200)
  } catch { return $false }
}

function Get-Sha256([string]$file) {
  return (Get-FileHash -Algorithm SHA256 -LiteralPath $file).Hash.ToLowerInvariant()
}

function Test-VersionNewer([string]$candidate, [string]$current) {
  try {
    $a = [version]($candidate.TrimStart('vV'))
    $b = [version]($current.TrimStart('vV'))
    return ($a -gt $b)
  } catch { return $false }
}

function Verify-MetadataSignature([string]$jsonPath, [string]$metaUrl) {
  $sigUrl = "$metaUrl.sig"
  if (-not (Test-UrlExists $sigUrl)) {
    return [pscustomobject]@{ Present = $false; Verified = $false; Reason = 'absent (interim: relying on HTTPS + MSI SHA-256)' }
  }
  $sigTmp = Join-Path $env:TEMP 'swi-latest.json.sig'
  Get-WebFile $sigUrl $sigTmp
  $sigB64 = (Get-Content $sigTmp -Raw).Trim()
  try {
    $rsa = [System.Security.Cryptography.RSA]::Create()
    $rsa.FromXmlString($script:PublicKeyXml)
    $bytes = [System.IO.File]::ReadAllBytes($jsonPath)
    $sigBytes = [Convert]::FromBase64String($sigB64)
    $ok = $rsa.VerifyData($bytes, $sigBytes,
      [System.Security.Cryptography.HashAlgorithmName]::SHA256,
      [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    return [pscustomobject]@{ Present = $true; Verified = $ok; Reason = $(if ($ok) { 'verified' } else { 'FAILED' }) }
  } catch {
    return [pscustomobject]@{ Present = $true; Verified = $false; Reason = "error: $($_.Exception.Message)" }
  }
}

function Get-InstalledVersion {
  $paths = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
  )
  foreach ($p in $paths) {
    $items = Get-ItemProperty $p -ErrorAction SilentlyContinue
    foreach ($it in $items) {
      if ($it.Publisher -match 'Swiftwave' -or $it.DisplayName -match 'Swiftwave') {
        if (-not [string]::IsNullOrWhiteSpace($it.DisplayVersion)) { return $it.DisplayVersion }
      }
    }
  }
  return $null
}

function Get-Latest([string]$url) {
  $tmp = Join-Path $env:TEMP 'swi-latest-bootstrap.json'
  Get-WebFile $url $tmp
  $json = Get-Content $tmp -Raw | ConvertFrom-Json
  if ($json.schemaVersion -ne 1) { throw "metadata schemaVersion != 1" }
  if ($json.product -ne 'SwiftwaveTweaks') { throw "metadata product mismatch: $($json.product)" }
  if ($json.installer.type -ne 'msi') { throw "installer.type != msi" }
  if (-not (Test-ApprovedUrl $json.installer.url)) { throw "installer.url host not approved: $($json.installer.url)" }
  if ([string]::IsNullOrWhiteSpace($json.installer.sha256)) { throw "installer.sha256 missing" }
  return [pscustomobject]@{ Json = $json; Path = $tmp; Url = $url }
}

function Test-IsAdmin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Resolve-BootstrapperPath {
  if (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) { return $PSCommandPath }
  # irm|iex case: no on-disk path. Re-fetch the bootstrapper from the approved
  # host, verify its hash against the published install.ps1.sha256, and run that.
  $url = 'https://swiftwave.github.io/swiftwave-tweaks/install.ps1'
  $tmp = Join-Path $env:TEMP 'swi-install.ps1'
  Get-WebFile $url $tmp
  $hashUrl = "$url.sha256"
  if (Test-UrlExists $hashUrl) {
    $htmp = Join-Path $env:TEMP 'swi-install-downloaded.sha256'
    Get-WebFile $hashUrl $htmp
    $expected = ((Get-Content $htmp -Raw) -split '\s+')[0].ToLowerInvariant()
    $actual = Get-Sha256 $tmp
    if ($actual -ne $expected) { throw "Downloaded bootstrapper hash mismatch (expected $expected, got $actual)" }
  }
  return $tmp
}

function Relaunch-Elevated([string[]]$hopArgs) {
  $exe = (Get-Process -Id $PID).Path
  try { $scriptPath = Resolve-BootstrapperPath } catch { Write-Err "Cannot resolve bootstrapper for elevation: $($_.Exception.Message)"; return $false }
  if (-not $scriptPath) { Write-Err "Cannot determine script path for elevation"; return $false }
  $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $scriptPath) + $hopArgs
  $quoted = foreach ($a in $all) { if ($a -match '\s') { '"' + $a + '"' } else { $a } }
  $argLine = $quoted -join ' '
  try {
    Start-Process -FilePath $exe -ArgumentList $argLine -Verb RunAs -Wait
    return $true
  } catch [System.ComponentModel.Win32Exception] {
    if ($_.Exception.NativeErrorCode -eq 1223) { Write-Err "UAC elevation was cancelled by the user."; return $false }
    Write-Err "Elevation failed: $($_.Exception.Message)"; return $false
  }
}

function Install-Msi([string]$msi, [string]$sha256, [long]$size, [string]$ver) {
  if (-not (Test-Path -LiteralPath $msi)) { throw "MSI not found: $msi" }
  $actualHash = Get-Sha256 $msi
  if ($actualHash -ne $sha256.ToLowerInvariant()) {
    throw "Refusing install: SHA-256 mismatch (expected $sha256, got $actualHash)"
  }
  $actualSize = (Get-Item -LiteralPath $msi).Length
  if ($size -ge 0 -and $actualSize -ne $size) {
    throw "Refusing install: size mismatch (expected $size, got $actualSize)"
  }
  $log = Join-Path $env:TEMP ("swi-msi-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + ".log")
  Write-Step "Installing Swiftwave Tweaks $ver (msiexec /qn /norestart)..."
  $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', "`"$msi`"", '/qn', '/norestart', '/L*v', "`"$log`"") -Wait -PassThru
  Write-Host "    msiexec exit code: $($p.ExitCode)"
  if ($p.ExitCode -notin @(0, 3010)) { throw "msiexec failed (exit $($p.ExitCode)); log: $log" }
  $detected = Get-InstalledVersion
  if (-not $detected) { throw "Install reported success but Swiftwave Tweaks not registered in ARP" }
  Write-Ok "Installed and registered in ARP: $detected"
  return $true
}

function Install-Companion([bool]$install) {
  if (-not $install) { return }
  Write-Step "Installing companion (Swiftwave Tweaks Installer) for current user..."
  $base = 'https://swiftwave.github.io/swiftwave-tweaks/update-agent'
  $exeUrl = "$base/SwiftwaveTweaksInstaller.exe"
  $hashUrl = "$base/SwiftwaveTweaksInstaller.exe.sha256"
  if (-not (Test-UrlExists $exeUrl)) { Write-Warn2 "Companion not published at $exeUrl; skipping."; return }
  $tmp = Join-Path $env:TEMP 'swi-companion.exe'
  Get-WebFile $exeUrl $tmp
  $expected = $null
  if (Test-UrlExists $hashUrl) {
    $htmp = Join-Path $env:TEMP 'swi-companion.sha256'
    Get-WebFile $hashUrl $htmp
    $line = Get-Content $htmp -Raw
    $expected = ($line -split '\s+')[0].ToLowerInvariant()
  }
  if ($expected) {
    $actual = Get-Sha256 $tmp
    if ($actual -ne $expected) { throw "Companion SHA-256 mismatch (expected $expected, got $actual)" }
    Write-Ok "Companion SHA-256 verified."
  } else {
    Write-Warn2 "Companion hash file absent; installed without hash verification (HTTPS only)."
  }
  $destDir = Join-Path $env:LOCALAPPDATA 'Programs\SwiftwaveTweaksInstaller'
  New-Item -ItemType Directory -Force -Path $destDir | Out-Null
  $dest = Join-Path $destDir 'SwiftwaveTweaksInstaller.exe'
  Copy-Item -LiteralPath $tmp -Destination $dest -Force
  $startDir = [Environment]::GetFolderPath('Programs')
  $lnk = Join-Path $startDir 'Swiftwave Tweaks Installer.lnk'
  try {
    $ws = New-Object -ComObject WScript.Shell
    $s = $ws.CreateShortcut($lnk); $s.TargetPath = $dest; $s.Save()
  } catch { Write-Warn2 "Could not create Start Menu shortcut: $($_.Exception.Message)" }
  try {
    Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'SwiftwaveTweaksInstaller' -Value "`"$dest`" --background-check" -Type String
  } catch { Write-Warn2 "Could not register logon background check: $($_.Exception.Message)" }
  Write-Ok "Companion installed: $dest"
}

# ---------- -VerifyBootstrapper: hash-pin the bootstrapper itself ----------
if ($VerifyBootstrapper) {
  $selfPath = $PSCommandPath
  if (-not $selfPath) { Write-Err "-VerifyBootstrapper requires running from a saved file (not irm|iex)."; exit 2 }
  $hashUrl = 'https://swiftwave.github.io/swiftwave-tweaks/install.ps1.sha256'
  $htmp = Join-Path $env:TEMP 'swi-install.ps1.sha256'
  try { Get-WebFile $hashUrl $htmp } catch { Write-Err "Could not fetch install.ps1.sha256: $($_.Exception.Message)"; exit 2 }
  $line = Get-Content $htmp -Raw
  $expected = ($line -split '\s+')[0].ToLowerInvariant()
  $actual = Get-Sha256 $selfPath
  if ($actual -ne $expected) { Write-Err "Bootstrapper hash mismatch.`n  expected: $expected`n  got:      $actual"; exit 2 }
  Write-Ok "Bootstrapper hash verified against published install.ps1.sha256."
}

# ---------- Elevated hop: install an already-verified MSI ----------
if (-not [string]::IsNullOrWhiteSpace($VerifiedMsi)) {
  if (-not (Test-IsAdmin)) { Write-Err "Internal error: elevation hop ran without admin rights."; exit 1 }
  Install-Msi -msi $VerifiedMsi -sha256 $ExpectedSha256 -size $ExpectedSize -ver $Version | Out-Null
  Install-Companion (-not $NoCompanion.IsPresent)
  Write-Ok "Done."
  exit 0
}

# ---------- Main flow ----------
Write-Step "Fetching latest metadata from $MetadataUrl ..."
$latest = Get-Latest $MetadataUrl
$ver = $latest.Json.version
Write-Host "    latest version : $ver"
Write-Host "    installer URL  : $($latest.Json.installer.url)"
Write-Host "    expected SHA-256: $($latest.Json.installer.sha256)"
Write-Host "    expected size  : $($latest.Json.installer.size)"

$sig = Verify-MetadataSignature $latest.Path $MetadataUrl
if ($sig.Present) {
  if ($sig.Verified) { Write-Ok "metadata signature: verified" }
  else { Write-Err "metadata signature present but verification FAILED"; exit 1 }
} else {
  Write-Warn2 "metadata signature: $($sig.Reason)"
}

$installed = Get-InstalledVersion
if ($installed -and -not (Test-VersionNewer $ver $installed)) {
  Write-Ok "Already up to date (installed $installed, latest $ver)."
  Install-Companion (-not $NoCompanion.IsPresent)
  Write-Ok "Done."
  exit 0
}

$msiUrl = $latest.Json.installer.url
$expectedHash = "$($latest.Json.installer.sha256)".ToLowerInvariant()
$expectedSize = [int64]$latest.Json.installer.size
$msiTmp = Join-Path $env:TEMP "swi-SwiftwaveTweaks-$ver.msi"

Write-Step "Downloading MSI from approved host (no redirects allowed)..."
Get-WebFile $msiUrl $msiTmp
$actualHash = Get-Sha256 $msiTmp
$actualSize = (Get-Item -LiteralPath $msiTmp).Length
Write-Host "    actual SHA-256: $actualHash"
Write-Host "    actual size   : $actualSize"

if ($actualHash -ne $expectedHash) {
  Remove-Item -LiteralPath $msiTmp -Force -ErrorAction SilentlyContinue
  Write-Err "SHA-256 mismatch — aborted. Unverified bytes deleted."; exit 1
}
if ($expectedSize -gt 0 -and $actualSize -ne $expectedSize) {
  Remove-Item -LiteralPath $msiTmp -Force -ErrorAction SilentlyContinue
  Write-Err "Size mismatch — aborted. Unverified bytes deleted."; exit 1
}
Write-Ok "MSI verified (SHA-256 + size match)."

$companionArg = if ($NoCompanion.IsPresent) { @('-NoCompanion') } else { @() }
if (Test-IsAdmin) {
  Install-Msi -msi $msiTmp -sha256 $expectedHash -size $expectedSize -ver $ver | Out-Null
  Install-Companion (-not $NoCompanion.IsPresent)
} else {
  Write-Step "Per-machine install requires elevation. Requesting UAC..."
  $hopArgs = @('-VerifiedMsi', $msiTmp, '-ExpectedSha256', $expectedHash, '-ExpectedSize', "$expectedSize", '-Version', $ver) + $companionArg
  $ok = Relaunch-Elevated $hopArgs
  if (-not $ok) { exit 1 }
}

Write-Ok "Done."
