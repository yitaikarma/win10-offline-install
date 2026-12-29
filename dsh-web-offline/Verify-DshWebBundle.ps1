<#
.SYNOPSIS
    Verify a DeepSeek Harness (web) offline bundle: before shipping it, and again after the USB trip.

.DESCRIPTION
    Read-only. Everything BUILD.md's checklist asks for, in one command, so nothing has to be
    pasted line by line:

      1. bundle-manifest.json exists, parses, and carries the expected schemaVersion
      2. mode / targetPlatform / dshVersion / nodeFloor are the ones this bundle must have
      3. packagedTarball exists and its SHA256 matches tarballSha256
      4. app mode     : appFileCount / appBytes match the app\ tree on disk, every recorded
                        native package is present, and no package belongs to another platform
         npmcache mode: the npm cache is populated and app\ is absent (mode stays honest)
      5. docs\ exists (authored notes + version-matched package READMEs)
      6. the bundle is self-contained (installer, upgrade script, verify script, both .cmd,
         both upgrade docs)
      7. smoke test (app mode on win32-x64 only): the staged CLI reports the manifest version,
         the shipped web profile composes offline, koffi loads, and native binaries are present
      8. optional -OfflineInstallCheck: install from THIS bundle's npm-cache into a temporary
         prefix and re-scan the result, proving the cache can satisfy a target install

    Exit code 0 = every check passed; 1 = at least one failure.

    Run it on the build machine after Make-DshWebOfflineBundle.ps1, and again on the
    air-gapped host right after Unblock-File: the second run proves the copy survived the
    trip before anything is installed.

.PARAMETER BundleDir
    Optional override. With no argument the script verifies the folder it sits in when that
    folder holds bundle-manifest.json (the carried copy inside a bundle), otherwise
    <script folder>\dsh-web-offline-bundle (the copy in the component folder).

.PARAMETER SkipSmoke
    Skip check 7 (it starts the staged CLI, which would otherwise create a state directory -
    this checker points DSH_HOME at a temporary folder so nothing is left behind anyway).

.PARAMETER OfflineInstallCheck
    Also run check 8. Needs npm and network-free cache access; it writes a temporary prefix
    (a few hundred MB) under the system temp folder and deletes it afterwards. Install
    scripts are skipped on purpose: this proves the cache resolves the win32-x64 tree, while
    native-load ability can only be proven on the target platform.

.EXAMPLE
    .\Verify-DshWebBundle.ps1
    .\Verify-DshWebBundle.ps1 -BundleDir ..\dsh-web-offline-bundle
    .\Verify-DshWebBundle.ps1 -OfflineInstallCheck
#>
[CmdletBinding()]
param(
    [string]$BundleDir,
    [switch]$SkipSmoke,
    [switch]$OfflineInstallCheck
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Contract with Make/Install/Upgrade (asserted by Test-DshWebOfflineScripts.ps1).
$DshPackage          = '@deepseek-ai/dsh'
$BundleSchemaVersion = 1
$TargetPlatform      = 'win32-x64'
$PlatformPattern     = '(^|[-/])(win32|windows|win|darwin|macos|mac|linux|freebsd|android|sunos)-(x64|arm64|arm|ia32|ppc64|s390x|riscv64)(-|$)'
$Win32X64Pattern     = '(^|[-/])(win32|windows|win)-x64(-|$)'

# Do NOT trust $PSScriptRoot: on some Windows PowerShell hosts it binds as an EMPTY STRING
# (README trap 23) and Split-Path/Join-Path then refuse it. Resolve in the body, three levels
# deep; the Path-property probe matters because a script BLOCK has no Path and StrictMode
# makes reading a missing property a terminating error.
$scriptDir = $PSScriptRoot
if (-not $scriptDir) {
    $myCommand = $MyInvocation.MyCommand
    if ($myCommand -and $myCommand.PSObject.Properties['Path'] -and $myCommand.Path) {
        $scriptDir = Split-Path -Parent $myCommand.Path
    }
}
if (-not $scriptDir) { $scriptDir = (Get-Location).Path }

$failures = New-Object System.Collections.Generic.List[string]
function Pass([string]$Message) { Write-Host "  OK    $Message" -ForegroundColor Green }
function Fail([string]$Message) { $script:failures.Add($Message) | Out-Null; Write-Host "  FAIL  $Message" -ForegroundColor Red }
function Note([string]$Message) { Write-Host "  note  $Message" -ForegroundColor Yellow }
function Section([string]$Text) { Write-Host "`n==> $Text" -ForegroundColor Cyan }

# Running a native command that writes to stderr while $ErrorActionPreference is 'Stop' makes
# Windows PowerShell raise a terminating NativeCommandError (even with 2>&1), which would kill
# this checker mid-run. Relax it and trust the exit code, as the other scripts do.
function Invoke-NativeCapture([string]$Command, [string[]]$Arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $text = ''
    $code = -1
    try {
        $text = (& $Command @Arguments 2>&1 | Out-String).Trim()
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{ Text = $text; ExitCode = $code }
}

function Get-Prop($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

function Get-AppModulesDir([string]$Prefix) {
    $win = Join-Path $Prefix 'node_modules'
    if (Test-Path $win) { return $win }
    $unix = Join-Path (Join-Path $Prefix 'lib') 'node_modules'
    if (Test-Path $unix) { return $unix }
    return $win
}

function Test-PackageUnder([string]$Root, [string]$PackageName) {
    $parts = $PackageName.Split('/')
    $leaf = $parts[$parts.Count - 1]
    $scope = $null
    if ($parts.Count -gt 1) { $scope = $parts[0] }
    $winModules  = Join-Path $Root 'node_modules'
    $unixModules = Join-Path (Join-Path $Root 'lib') 'node_modules'
    $winNested   = Join-Path (Join-Path (Join-Path $winModules '@deepseek-ai') 'dsh') 'node_modules'
    $unixNested  = Join-Path (Join-Path (Join-Path $unixModules '@deepseek-ai') 'dsh') 'node_modules'
    foreach ($base in @($winModules, $winNested, $unixModules, $unixNested)) {
        if (-not (Test-Path $base)) { continue }
        $dir = $base
        if ($scope) { $dir = Join-Path $dir $scope }
        $dir = Join-Path $dir $leaf
        if (Test-Path (Join-Path $dir 'package.json')) { return $true }
    }
    foreach ($hit in @(Get-ChildItem -Path $Root -Recurse -Directory -Filter $leaf -ErrorAction SilentlyContinue)) {
        if ($scope -and $hit.Parent.Name -ne $scope) { continue }
        if (Test-Path (Join-Path $hit.FullName 'package.json')) { return $true }
    }
    return $false
}

# Platform-suffixed package directories under a node_modules root. Naming is not uniform
# (README trap 20), recursion is mandatory (trap 17: npm nests a global install's deps).
function Get-PlatformPackages([string]$NodeModulesRoot) {
    $native = New-Object System.Collections.Generic.List[string]
    $foreign = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path $NodeModulesRoot)) {
        return [pscustomobject]@{ Native = @(); Foreign = @() }
    }
    $nmRoots = New-Object System.Collections.Generic.List[string]
    $nmRoots.Add($NodeModulesRoot)
    foreach ($nested in @(Get-ChildItem -Path $NodeModulesRoot -Recurse -Directory -Filter 'node_modules' -Force -ErrorAction SilentlyContinue)) {
        $nmRoots.Add($nested.FullName)
    }
    $candidates = New-Object System.Collections.Generic.List[string]
    foreach ($nmRoot in $nmRoots) {
        foreach ($entry in @(Get-ChildItem -Path $nmRoot -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($entry.Name -eq 'node_modules') { continue }
            if ($entry.Name.StartsWith('@')) {
                foreach ($scoped in @(Get-ChildItem -Path $entry.FullName -Directory -Force -ErrorAction SilentlyContinue)) {
                    $candidates.Add("$($entry.Name)/$($scoped.Name)")
                }
            } else {
                $candidates.Add($entry.Name)
            }
        }
    }
    foreach ($name in @($candidates | Sort-Object -Unique)) {
        if ("$name" -match $PlatformPattern) {
            if ("$name" -match $Win32X64Pattern) { $native.Add("$name") } else { $foreign.Add("$name") }
        }
    }
    return [pscustomobject]@{ Native = @($native); Foreign = @($foreign) }
}

function Get-TotalBytes($Items) {
    $list = @($Items)
    if ($list.Count -eq 0) { return 0 }
    $sum = ($list | Measure-Object -Property Length -Sum).Sum
    if ($null -eq $sum) { return 0 }
    return $sum
}

# ---------------------------------------------------------------- locate the bundle
if (-not $BundleDir) {
    if (Test-Path (Join-Path $scriptDir 'bundle-manifest.json')) {
        $BundleDir = $scriptDir
    } elseif (Test-Path (Join-Path (Join-Path $scriptDir 'dsh-web-offline-bundle') 'bundle-manifest.json')) {
        $BundleDir = Join-Path $scriptDir 'dsh-web-offline-bundle'
        Write-Host "No manifest next to this script - verifying $BundleDir"
    } else {
        Write-Host 'No bundle found: expected bundle-manifest.json in' -ForegroundColor Red
        Write-Host "  $scriptDir" -ForegroundColor Red
        Write-Host "  $(Join-Path $scriptDir 'dsh-web-offline-bundle')" -ForegroundColor Red
        Write-Host 'Build one first (see BUILD.md), or pass -BundleDir <folder>.' -ForegroundColor Red
        exit 1
    }
}
$BundleDir = [System.IO.Path]::GetFullPath($BundleDir)
Write-Host "Verifying bundle: $BundleDir"

# ---------------------------------------------------------------- manifest
Section 'Manifest'
$manifestPath = Join-Path $BundleDir 'bundle-manifest.json'
if (-not (Test-Path $manifestPath)) {
    Write-Host '  FAIL  bundle-manifest.json is missing (<bundle> is not a bundle)' -ForegroundColor Red
    exit 1
}
$manifest = Get-Content -Path $manifestPath -Raw | ConvertFrom-Json

$schemaVersion = Get-Prop $manifest 'schemaVersion'
if ($null -eq $schemaVersion) { Fail 'manifest has no schemaVersion' }
elseif ([int]$schemaVersion -ne $BundleSchemaVersion) { Fail "manifest schemaVersion is $schemaVersion, this checker expects $BundleSchemaVersion" }
else { Pass "schemaVersion $schemaVersion" }

$mode = "$(Get-Prop $manifest 'mode')"
if ($mode -ne 'app' -and $mode -ne 'npmcache') { Fail "manifest mode is '$mode' (expected app or npmcache)" }
else { Pass "mode $mode" }

$targetPlatform = "$(Get-Prop $manifest 'targetPlatform')"
if ($targetPlatform -ne $TargetPlatform) { Fail "manifest targetPlatform is '$targetPlatform' (expected $TargetPlatform)" }
else { Pass "targetPlatform $targetPlatform" }

$version = "$(Get-Prop $manifest 'dshVersion')"
if (-not $version) { Fail 'manifest has no dshVersion' }
else { Pass "$DshPackage $version" }

$nodeFloor = "$(Get-Prop $manifest 'nodeFloor')"
if (-not $nodeFloor) { Fail 'manifest has no nodeFloor - the installer cannot enforce the Node minimum' }
else { Pass "nodeFloor $nodeFloor (known good: $(Get-Prop $manifest 'nodeKnownGood'))" }

$buildNode = "$(Get-Prop $manifest 'nodeVersionUsed')"
if (-not $buildNode) { Note 'manifest records no nodeVersionUsed (older bundle): the target cannot be told which Node built it' }
else { Pass "built with Node $buildNode" }

$nativePackages = @(Get-Prop $manifest 'nativePackages')
$nativePackages = @($nativePackages | Where-Object { $_ })
$foreignRecorded = @($nativePackages | Where-Object { "$_" -notmatch $Win32X64Pattern })
if ($foreignRecorded.Count -gt 0) { Fail "manifest records non-win32-x64 packages: $($foreignRecorded -join ', ')" }
elseif ($nativePackages.Count -eq 0) { Fail "manifest records no $TargetPlatform native package - the tree was resolved for the wrong platform or the scan found nothing" }
else { Pass "nativePackages ($($nativePackages.Count)): $($nativePackages -join ', ')" }

$scriptPkgs = @(Get-Prop $manifest 'installScripts')
$scriptPkgs = @($scriptPkgs | Where-Object { $_ })
if ($scriptPkgs.Count -eq 0) { Note 'manifest records no installScripts (the installer then uses its built-in list)' }
else { Pass "installScripts: $($scriptPkgs -join ', ')" }

# ---------------------------------------------------------------- tarball
Section 'Release tarball (the upgrade target)'
$tarballName = "$(Get-Prop $manifest 'packagedTarball')"
$tarballHash = "$(Get-Prop $manifest 'tarballSha256')"
if (-not $tarballName) { Fail 'manifest has no packagedTarball' }
else {
    $tarballPath = Join-Path $BundleDir $tarballName
    if (-not (Test-Path $tarballPath)) { Fail "packaged tarball $tarballName is missing" }
    else {
        $actual = (Get-FileHash -Path $tarballPath -Algorithm SHA256).Hash
        $sizeKb = [math]::Round((Get-Item $tarballPath).Length / 1KB, 1)
        if (-not $tarballHash) { Fail "manifest has no tarballSha256 - cannot verify $tarballName" }
        elseif ($actual -ne $tarballHash) { Fail "tarball SHA256 mismatch: manifest $tarballHash, file $actual (copy is damaged - get it again)" }
        else { Pass "$tarballName $sizeKb KB, SHA256 matches" }
    }
}

# ---------------------------------------------------------------- payload
$appDir = Join-Path $BundleDir 'app'
$cacheDir = Join-Path $BundleDir 'npm-cache'

if ($mode -eq 'app') {
    Section 'App tree'
    if (-not (Test-Path $appDir)) { Fail 'mode is app but app\ is missing' }
    else {
        $files = @(Get-ChildItem -Path $appDir -Recurse -File -Force -ErrorAction SilentlyContinue)
        $bytes = Get-TotalBytes $files
        $expectedCount = Get-Prop $manifest 'appFileCount'
        $expectedBytes = Get-Prop $manifest 'appBytes'
        if ($null -eq $expectedCount -or $null -eq $expectedBytes) { Fail 'manifest has no appFileCount/appBytes to compare against' }
        else {
            if ($files.Count -ne [int]$expectedCount) { Fail "app tree file count mismatch: expected $expectedCount, found $($files.Count)" }
            elseif ([long]$bytes -ne [long]$expectedBytes) { Fail "app tree byte mismatch: expected $expectedBytes, found $bytes" }
            else { Pass "app tree matches the manifest: $($files.Count) files / $([math]::Round($bytes / 1MB, 1)) MB" }
        }

        $missingNative = New-Object System.Collections.Generic.List[string]
        foreach ($pkg in $nativePackages) {
            if (-not (Test-PackageUnder $appDir "$pkg")) { $missingNative.Add("$pkg") }
        }
        if ($missingNative.Count -gt 0) { Fail "native package(s) missing under app\: $($missingNative -join ', ')" }
        else { Pass 'every recorded native package is present' }

        $scan = Get-PlatformPackages (Get-AppModulesDir $appDir)
        if ($scan.Foreign.Count -gt 0) { Fail "app\ contains packages for another platform: $($scan.Foreign -join ', ')" }
        else { Pass "platform scan: $($scan.Native.Count) $TargetPlatform package(s), no foreign platform packages" }
    }
} elseif ($mode -eq 'npmcache') {
    Section 'npm cache (the payload)'
    $cacache = Join-Path $cacheDir '_cacache'
    if (-not (Test-Path $cacache)) { Fail 'mode is npmcache but npm-cache\_cacache is missing' }
    else {
        $cacheFiles = @(Get-ChildItem -Path $cacheDir -Recurse -File -Force -ErrorAction SilentlyContinue)
        $cacheBytes = Get-TotalBytes $cacheFiles
        if ($cacheFiles.Count -lt 10) { Fail "npm cache looks empty ($($cacheFiles.Count) files)" }
        else { Pass "npm cache: $($cacheFiles.Count) files / $([math]::Round($cacheBytes / 1MB, 1)) MB" }
        # The manifest recorded the cache shape at build time; a mismatch means the cache was
        # truncated (partial USB copy) even though _cacache is still present.
        $expectedCacheCount = Get-Prop $manifest 'cacheFileCount'
        $expectedCacheBytes = Get-Prop $manifest 'cacheBytes'
        if ($null -eq $expectedCacheCount -or $null -eq $expectedCacheBytes) {
            Note 'manifest has no cacheFileCount/cacheBytes to compare against'
        } elseif ($cacheFiles.Count -ne [int]$expectedCacheCount) {
            Fail "npm cache file count mismatch: expected $expectedCacheCount, found $($cacheFiles.Count)"
        } elseif ([long]$cacheBytes -ne [long]$expectedCacheBytes) {
            Fail "npm cache byte mismatch: expected $expectedCacheBytes, found $cacheBytes"
        } else {
            Pass 'npm cache matches the manifest'
        }
    }
    if (Test-Path $appDir) {
        Note 'app\ also exists (mode app bundles may carry both): the installer prefers the manifest mode'
    } else {
        Pass 'app\ absent, consistent with mode npmcache'
    }
}

# ---------------------------------------------------------------- docs + self-containment
Section 'Documentation and entry points'
$docsDir = Join-Path $BundleDir 'docs'
if (-not (Test-Path $docsDir)) {
    Fail 'docs\ is missing (the air-gapped host has no other documentation source)'
} else {
    $mdCount = @(Get-ChildItem -Path $docsDir -Recurse -File -Filter '*.md' -ErrorAction SilentlyContinue).Count
    if ($mdCount -eq 0) { Fail 'docs\ holds no markdown pages' }
    else { Pass "docs: $mdCount markdown page(s)" }
    $pkgDocs = @(Get-ChildItem -Path (Join-Path $docsDir 'packages') -Recurse -File -Filter 'README*.md' -ErrorAction SilentlyContinue).Count
    if ($pkgDocs -eq 0) { Note 'docs\packages is empty - the version-matched package READMEs were not collected' }
    else { Pass "docs\packages: $pkgDocs version-matched package README page(s)" }
}

foreach ($name in @('Install-DshWebOffline.ps1', 'Upgrade-DshWebOffline.ps1', 'install.cmd',
                    'upgrade.cmd', 'UPGRADE.md', 'UPGRADE-BRIEF.md')) {
    if (Test-Path (Join-Path $BundleDir $name)) { Pass "$name present" } else { Fail "$name missing (the bundle must be self-contained)" }
}
if (Test-Path (Join-Path $BundleDir 'Verify-DshWebBundle.ps1')) {
    Pass 'Verify-DshWebBundle.ps1 present (the target can verify the copy with no arguments)'
} else {
    Note 'this bundle predates Verify-DshWebBundle.ps1 so it is not carried. Install and upgrade do not need it, but the air-gapped host then cannot verify the USB copy itself - copy this script into the bundle folder, or rebuild, to enable that.'
}

# ---------------------------------------------------------------- smoke test
Section 'Smoke test'
$isWinX64 = ($env:OS -eq 'Windows_NT') -and [Environment]::Is64BitOperatingSystem
if ($SkipSmoke) {
    Note '-SkipSmoke: the staged tree was not exercised'
} elseif ($mode -ne 'app') {
    Note 'mode npmcache: there is no staged tree to run (the target installs it); -OfflineInstallCheck proves the cache instead'
} elseif (-not $isWinX64) {
    Note 'this host is not Windows x64, so the staged tree cannot be executed here'
} else {
    $launcher = Join-Path $appDir 'dsh.cmd'
    if (-not (Test-Path $launcher)) { Fail 'app\dsh.cmd is missing' }
    else {
        $cliRun = Invoke-NativeCapture -Command $launcher -Arguments @('--version')
        if ($cliRun.ExitCode -ne 0) { Fail "app\dsh.cmd --version exited $($cliRun.ExitCode): $($cliRun.Text)" }
        elseif ($cliRun.Text -notmatch [regex]::Escape($version)) { Fail "app\dsh.cmd --version reported '$($cliRun.Text)' instead of $version" }
        else { Pass "staged CLI runs: $($cliRun.Text)" }

        # The shipped web profile must compose from the installation alone. DSH_HOME is
        # pointed at a temporary folder so this probe leaves no state on this machine.
        $probeHome = Join-Path ([System.IO.Path]::GetTempPath()) ("dsh-verify-" + [guid]::NewGuid().ToString('n').Substring(0, 8))
        New-Item -ItemType Directory -Force -Path $probeHome | Out-Null
        $previousDshHome = $env:DSH_HOME
        try {
            $env:DSH_HOME = $probeHome
            $dumpRun = Invoke-NativeCapture -Command $launcher -Arguments @('--profile', 'web', '--dump-config')
            if ($dumpRun.ExitCode -ne 0) { Fail "dsh --profile web --dump-config exited $($dumpRun.ExitCode): $(($dumpRun.Text -split "`n" | Select-Object -First 1))" }
            elseif ($dumpRun.Text -notmatch 'dsh-web-app' -or $dumpRun.Text -notmatch 'dsh-base') {
                Fail 'the composed web profile does not contain both shipped bundles (dsh-base, dsh-web-app)'
            } else {
                Pass 'offline web profile composes (dsh-base + dsh-web-app, no registry)'
            }
        } finally {
            $env:DSH_HOME = $previousDshHome
            Remove-Item -Recurse -Force $probeHome -ErrorAction SilentlyContinue
        }
    }

    $nodeCmd = Get-Command 'node' -ErrorAction SilentlyContinue
    if (-not $nodeCmd) { Fail 'node is not on PATH - the air-gapped host needs the supported Node version' }
    else {
        # koffi is a dependency OF dsh and npm 11 nests those under the package, so the probe
        # has to run from a directory that can see dsh's own node_modules.
        $probeDirs = @((Join-Path (Join-Path (Get-AppModulesDir $appDir) '@deepseek-ai') 'dsh'), (Get-AppModulesDir $appDir))
        $loaded = $null
        $notFound = $null
        $loadFailed = $null
        foreach ($probeDir in $probeDirs) {
            if (-not (Test-Path $probeDir)) { continue }
            Push-Location $probeDir
            try {
                $probe = Invoke-NativeCapture -Command 'node' -Arguments @('-e', "require('koffi'); console.log('koffi ok')")
            } finally {
                Pop-Location
            }
            if ($probe.ExitCode -eq 0) { $loaded = $probe; break }
            # Keep the informative outcome: "not resolvable here" is a note, but "found and
            # refused to load" is the real ABI/PE failure this check exists for. A later probe
            # directory must not mask it (that is exactly how a broken module hides).
            if ($probe.Text -match 'Cannot find module') { if (-not $notFound) { $notFound = $probe } }
            elseif (-not $loadFailed) { $loadFailed = $probe }
        }
        if ($loaded) { Pass "native module loads: $($loaded.Text)" }
        elseif ($loadFailed) { Fail "require('koffi') failed - the native module cannot run on this Node: $(($loadFailed.Text -split "`n" | Select-Object -First 1))" }
        elseif ($notFound) { Note 'koffi is not resolvable by name from either probe directory (nested layout?) - the platform scan and the binary count below still cover presence' }
        else { Fail 'could not probe koffi: no dsh package directory under app\' }
    }

    $binaries = @(Get-ChildItem -Path (Get-AppModulesDir $appDir) -Recurse -Include '*.node', '*.dll' -File -ErrorAction SilentlyContinue)
    if ($binaries.Count -eq 0) { Fail 'no *.node / *.dll under app\node_modules - the install scripts probably did not run' }
    else { Pass "$($binaries.Count) native binary file(s) present" }
}

# ---------------------------------------------------------------- optional offline install
Section 'Offline install check'
if (-not $OfflineInstallCheck) {
    Note 'not requested (-OfflineInstallCheck): the cache was not exercised by a real install'
} elseif ($mode -ne 'npmcache') {
    Note "mode is ${mode}: app\ already holds the tree, so there is nothing to resolve from the cache"
} else {
    $npmCmd = Get-Command 'npm' -ErrorAction SilentlyContinue
    if (-not $npmCmd) { Fail 'npm is not on PATH, so the cache cannot be exercised' }
    else {
        $probePrefix = Join-Path ([System.IO.Path]::GetTempPath()) ("dsh-cachecheck-" + [guid]::NewGuid().ToString('n').Substring(0, 8))
        New-Item -ItemType Directory -Force -Path $probePrefix | Out-Null
        try {
            $spec = $tarballPath
            if (-not $spec) { $spec = "$DshPackage@$version" }
            # --os/--cpu keep the resolution identical to the target's; --ignore-scripts because
            # native install scripts belong to the target platform (README trap 16). This proves
            # the cache is complete, not that the binaries can load on the target.
            $npmArgs = @('install', '-g', $spec, '--prefix', $probePrefix, '--cache', $cacheDir,
                         '--offline', '--ignore-scripts', '--os', 'win32', '--cpu', 'x64',
                         '--no-audit', '--no-fund', '--loglevel=error')
            $npmRun = Invoke-NativeCapture -Command 'npm' -Arguments $npmArgs
            if ($npmRun.ExitCode -ne 0) {
                Fail "offline install from this cache failed (exit $($npmRun.ExitCode)): $(($npmRun.Text -split "`n" | Select-Object -First 1))"
            } else {
                $scan = Get-PlatformPackages (Get-AppModulesDir $probePrefix)
                if ($scan.Foreign.Count -gt 0) {
                    Fail "the cache resolved packages for another platform: $($scan.Foreign -join ', ')"
                } else {
                    $missing = New-Object System.Collections.Generic.List[string]
                    foreach ($pkg in $nativePackages) { if (-not (Test-PackageUnder $probePrefix "$pkg")) { $missing.Add("$pkg") } }
                    if ($missing.Count -gt 0) { Fail "the cache did not resolve: $($missing -join ', ')" }
                    else { Pass "offline install from this cache resolved all $($nativePackages.Count) recorded native package(s), no foreign platform packages" }
                }
            }
        } finally {
            Remove-Item -Recurse -Force $probePrefix -ErrorAction SilentlyContinue
        }
    }
}

# ---------------------------------------------------------------- result
Write-Host ''
if ($failures.Count -eq 0) {
    Write-Host 'Bundle verified: safe to copy to USB (app mode) or to install.' -ForegroundColor Green
    exit 0
}
Write-Host "$($failures.Count) check(s) failed - DO NOT ship or install this bundle:" -ForegroundColor Red
foreach ($f in $failures) { Write-Host "  - $f" -ForegroundColor Red }
exit 1
