<#
.SYNOPSIS
    Pre-flight checks for the dsh-web-offline scripts. Run this before shipping a bundle.

.DESCRIPTION
    Read-only. Runs on the build machine (Windows PowerShell 5.1) or anywhere a
    PowerShell is available; it installs nothing and touches no system state.

    Checks:
      1. every .ps1 parses cleanly (PowerShell parser)
      2. Windows PowerShell 5.1 surface only:
         - Join-Path must never get three or more positional arguments
           (-AdditionalChildPath exists only in PowerShell 6.0+ and a 5.1 host
           fails with "A positional parameter cannot be found")
         - no PS 6/7-only syntax or cmdlets
      3. deliverables are ASCII (the target console is read in the OEM code page)
         and use CRLF line endings (LF-only .cmd files are a known cmd.exe risk)
      4. the cross-file contract still holds: the manifest schema version, the
         package name, the Node floor, the default port, the install-script list,
         the platform-package patterns and the "$scriptDir" resolution must AGREE
         between the build-side and target-side scripts. A drift here installs a
         broken tree on an air-gapped host months later, which is the expensive
         failure this catches.
      5. the .cmd entry points reference the scripts that exist, and every file the
         bundle is supposed to carry (installer, upgrade, verify, docs, offline
         notes) is present next to the scripts.
      6. host-portability guards: no $PSScriptRoot inside a param() default (it can
         bind as an empty string on some Windows PowerShell hosts), a
         $MyInvocation.MyCommand fallback in every script, and no bare
         $env:USERPROFILE/$env:APPDATA path building in the build-side script
         (both are $null on a Unix build host, and Join-Path then throws).

    Exit code 0 = all checks passed; 1 = at least one failure.

.PARAMETER RepoRoot
    Repository root. Only used to check that the package is still registered in
    the repo README and that its traps stay documented. Defaults to the script's
    parent folder.

.EXAMPLE
    .\Test-DshWebOfflineScripts.ps1
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Do NOT trust $PSScriptRoot: on some Windows PowerShell hosts it binds as an EMPTY STRING
# (README trap 23), and Split-Path/Join-Path then fail. Resolve it in the body, three levels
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
function Fail([string]$Message) { $script:failures.Add($Message) | Out-Null; Write-Host "    FAIL  $Message" -ForegroundColor Red }
function Pass([string]$Message) { Write-Host "    ok    $Message" -ForegroundColor Green }
function Section([string]$Text) { Write-Host "`n==> $Text" -ForegroundColor Cyan }
function Read-Source([string]$Name) { return (Get-Content -Path (Join-Path $scriptDir $Name) -Raw) }
$script:assertions = 0
function Assert-Match([string]$Name, [string]$Pattern, [string]$Label) {
    $script:assertions++
    $source = Read-Source $Name
    if ($source -match $Pattern) { Pass "$Label ($Name)" } else { Fail "$Label - expected /$Pattern/ in $Name" }
}
function Assert-NoMatch([string]$Name, [string]$Pattern, [string]$Label) {
    $script:assertions++
    $source = Read-Source $Name
    if ($source -notmatch $Pattern) { Pass "$Label ($Name)" } else { Fail "$Label - /$Pattern/ must NOT appear in $Name" }
}

$bundleDir = $scriptDir
$ps1Files = @(Get-ChildItem -Path $bundleDir -Filter '*.ps1' -File | Sort-Object Name)
$cmdFiles = @(Get-ChildItem -Path $bundleDir -Filter '*.cmd' -File | Sort-Object Name)
$deliverables = @($ps1Files + $cmdFiles)

# Tokens that do not exist on Windows PowerShell 5.1. The patterns are matched
# against the raw source; keep them specific to avoid false positives - note the
# trailing \b: a local variable such as $isWindowsHost is NOT the PowerShell 6.0+
# automatic variable $IsWindows, and a bare '\$IsWindows' pattern would flag it.
$ps7Only = @(
    @{ Name = 'null-coalescing ??';        Pattern = '\?\?' },
    @{ Name = 'null-conditional ?.';       Pattern = '\?\.' },
    @{ Name = 'type construction ::new(';  Pattern = '::new\(' },
    @{ Name = 'ConvertFrom-Json -AsHashtable'; Pattern = '-AsHashtable' },
    @{ Name = 'utf8NoBOM encoding';        Pattern = 'utf8NoBOM' },
    @{ Name = 'Test-Json';                 Pattern = '\bTest-Json\b' },
    @{ Name = 'Get-Error';                 Pattern = '\bGet-Error\b' },
    @{ Name = 'Get-Uptime';                Pattern = '\bGet-Uptime\b' },
    @{ Name = '$IsWindows';                Pattern = '\$\{?IsWindows\}?\b' },
    @{ Name = '$IsLinux';                  Pattern = '\$\{?IsLinux\}?\b' },
    @{ Name = 'ForEach-Object -Parallel';  Pattern = '-Parallel\b' },
    @{ Name = 'Join-String';               Pattern = '\bJoin-String\b' },
    @{ Name = 'Get-Content -AsByteStream'; Pattern = '-AsByteStream' },
    @{ Name = 'Invoke-RestMethod -SkipHttpErrorCheck'; Pattern = '-SkipHttpErrorCheck' },
    @{ Name = 'Get-ChildItem -FollowSymlink'; Pattern = '-FollowSymlink' }
)

Section 'Parsing and PowerShell 5.1 checks'
foreach ($file in $ps1Files) {
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) {
        foreach ($e in $errors) { Fail "$($file.Name):$($e.Extent.StartLineNumber) parse error: $($e.Message)" }
        continue
    }
    Pass "$($file.Name) parses ($($tokens.Count) tokens)"

    # Join-Path positional arity, checked on the AST rather than by text.
    $joinCalls = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Join-Path' }, $true)
    foreach ($call in $joinCalls) {
        $elements = @($call.CommandElements)
        $values = 0
        $valueParams = 0
        for ($i = 1; $i -lt $elements.Count; $i++) {
            $text = "$($elements[$i].Extent.Text)"
            if ($text.StartsWith('-')) {
                if ($text -in @('-Path', '-ChildPath', '-AdditionalChildPath')) { $valueParams++ }
                if ($text -eq '-AdditionalChildPath') { Fail "$($file.Name):$($call.Extent.StartLineNumber) Join-Path -AdditionalChildPath is PowerShell 6.0+" }
            } else {
                $values++
            }
        }
        $positional = $values - $valueParams
        if ($positional -gt 2) {
            Fail "$($file.Name):$($call.Extent.StartLineNumber) Join-Path called with $positional positional arguments (max 2 on PowerShell 5.1) - nest the calls"
        }
    }

    # Trap 23, checked on the AST: $PSScriptRoot inside a param() default. Resolved there it
    # can be an empty string on some hosts, and Split-Path refuses an empty Path.
    $paramBlocks = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.ParamBlockAst] }, $true)
    foreach ($pb in $paramBlocks) {
        $used = $pb.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -eq 'PSScriptRoot' }, $true)
        foreach ($v in $used) {
            Fail "$($file.Name):$($v.Extent.StartLineNumber) uses `$PSScriptRoot inside a param() default - resolve `$scriptDir in the body instead (trap 23)"
        }
    }

    $source = Get-Content -Path $file.FullName -Raw
    # Every script resolves its own directory with the three-level fallback.
    if ($source -notmatch 'MyInvocation\.MyCommand') { Fail "$($file.Name) has no `$MyInvocation.MyCommand fallback for `$scriptDir (trap 23)" }
    if ($source -notmatch "PSObject\.Properties\['Path'\]") { Fail "$($file.Name) does not probe the Path property before reading it (trap 23)" }

    # The token scan reads raw text, so it must ignore comment lines (the
    # compatibility comments legitimately name these constructs) and the
    # checker's own pattern table.
    $tokenScanExcluded = @('Test-DshWebOfflineScripts.ps1')
    $line = 0
    foreach ($rawLine in ($source -split "`r?`n")) {
        $line++
        if ($rawLine.TrimStart().StartsWith('#')) { continue }
        if ($tokenScanExcluded -contains $file.Name) { continue }
        foreach ($check in $ps7Only) {
            if ($rawLine -match $check.Pattern) { Fail "$($file.Name):$line uses $($check.Name)" }
        }
    }
}

Section 'Encoding and line endings'
foreach ($file in $deliverables) {
    $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
    $nonAscii = @($bytes | Where-Object { $_ -gt 127 })
    if ($nonAscii.Count -gt 0) { Fail "$($file.Name) is not pure ASCII ($($nonAscii.Count) byte(s) > 127)" }
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        Fail "$($file.Name) starts with a UTF-8 BOM (cmd.exe and PS 5.1 misread it)"
    }
    $crlf = 0
    for ($i = 1; $i -lt $bytes.Count; $i++) { if ($bytes[$i] -eq 10 -and $bytes[$i - 1] -eq 13) { $crlf++ } }
    $lf = @($bytes | Where-Object { $_ -eq 10 }).Count
    if ($lf -ne $crlf) { Fail "$($file.Name) has $($lf - $crlf) LF-only line ending(s); Windows deliverables must be CRLF" }
    if ($nonAscii.Count -eq 0 -and $lf -eq $crlf) { Pass "$($file.Name) is ASCII + CRLF ($lf lines)" }
}

Section 'Cross-file contract'
# The make/install/upgrade/verify/test scripts are standalone copies of the same
# constants on purpose (they ship separately), so the agreement has to be verified
# rather than assumed.
Assert-Match 'Make-DshWebOfflineBundle.ps1' '\$BundleSchemaVersion\s*=\s*1\b' 'make declares manifest schemaVersion 1'
Assert-Match 'Make-DshWebOfflineBundle.ps1' "\`$DshPackage\s*=\s*'@deepseek-ai/dsh'" 'make pins the npm package name'
Assert-Match 'Make-DshWebOfflineBundle.ps1' "\`$NodeFloor\s*=\s*'22\.19\.0'" 'make records the Node floor'
Assert-Match 'Make-DshWebOfflineBundle.ps1' '\$DefaultWebPort\s*=\s*3080' 'make records the default web port'
Assert-Match 'Make-DshWebOfflineBundle.ps1' "\`$TargetPlatform\s*=\s*'win32-x64'" 'make pins the target platform'

Assert-Match 'Install-DshWebOffline.ps1' 'this installer understands 1' 'install accepts manifest schemaVersion 1'
Assert-Match 'Install-DshWebOffline.ps1' "'@deepseek-ai/dsh'" 'install knows the npm package name'
Assert-Match 'Install-DshWebOffline.ps1' "\`$NodeFloor = '22\.19\.0'" 'install falls back to the same Node floor'
Assert-Match 'Install-DshWebOffline.ps1' '\[int\]\$WebPort\s*=\s*3080' 'install defaults to the same web port'
Assert-Match 'Install-DshWebOffline.ps1' 'PROCESSOR_ARCHITECTURE' 'install hard-checks the x64 target'
Assert-Match 'Install-DshWebOffline.ps1' '--dump-config' 'install composes the profile offline before booting'
Assert-Match 'Install-DshWebOffline.ps1' 'start-web\.cmd' 'install writes the start script'
Assert-Match 'Install-DshWebOffline.ps1' 'stop-web\.cmd' 'install writes the stop script'
Assert-Match 'Install-DshWebOffline.ps1' 'web-url\.cmd' 'install writes the activation-URL helper (the web surface is token-fenced)'
Assert-Match 'Install-DshWebOffline.ps1' 'current\.txt' 'install switches versions through current.txt'
Assert-Match 'Install-DshWebOffline.ps1' 'DshWeb' 'install registers the DshWeb logon task'
Assert-Match 'Install-DshWebOffline.ps1' 'nodeVersionUsed' 'install warns when the target Node differs from the build Node'

Assert-Match 'Upgrade-DshWebOffline.ps1' '-DryRun' 'upgrade can be dry-run'
Assert-Match 'Upgrade-DshWebOffline.ps1' 'current\.txt' 'upgrade switches versions through current.txt'
Assert-Match 'Upgrade-DshWebOffline.ps1' 'dsh-home-' 'upgrade snapshots the state folder before touching anything'

# Platform-package handling (README trap 20): a recursive scan with a foreign-platform
# rejection replaces a hardcoded native list, so an upstream release that adds or renames a
# native package is caught without editing the scripts.
foreach ($script in @('Make-DshWebOfflineBundle.ps1', 'Install-DshWebOffline.ps1', 'Upgrade-DshWebOffline.ps1')) {
    Assert-Match $script 'function Get-PlatformPackages' "recursive platform-package scan in $script"
    Assert-Match $script "\`$PlatformPattern\s*=\s*'\(" "platform-name pattern declared in $script"
    Assert-Match $script "\`$Win32X64Pattern\s*=\s*'\(" "win32-x64 acceptance pattern declared in $script"
}
Assert-Match 'Make-DshWebOfflineBundle.ps1' 'resolved packages for the wrong platform' 'make fails a wrong-platform tree'
Assert-Match 'Install-DshWebOffline.ps1' 'contains packages for another platform' 'install fails a wrong-platform tree'
Assert-Match 'Verify-DshWebBundle.ps1' 'Get-PlatformPackages' 'verify scans the bundle tree for platform packages'

# Host portability (traps 22/23).
Assert-Match 'Make-DshWebOfflineBundle.ps1' '\$residueHome\s*=\s*\$env:USERPROFILE' 'make resolves USERPROFILE with a fallback'
Assert-Match 'Make-DshWebOfflineBundle.ps1' '\$residueAppData\s*=\s*\$env:APPDATA' 'make resolves APPDATA with a fallback'
Assert-NoMatch 'Make-DshWebOfflineBundle.ps1' 'Join-Path \$env:USERPROFILE' 'make never Join-Paths a possibly-null USERPROFILE'
Assert-NoMatch 'Make-DshWebOfflineBundle.ps1' 'Join-Path \$env:APPDATA' 'make never Join-Paths a possibly-null APPDATA'
Assert-Match 'Make-DshWebOfflineBundle.ps1' 'Get-NpmGlobalModulesRoot' 'make handles the Windows and Unix npm global layouts'

# Every package the installer must allow scripts for has to be declared by make too.
foreach ($pkg in @('koffi', 'node-pty', 'protobufjs', '@deepseek-ai/dsh-subprocess-local')) {
    Assert-Match 'Make-DshWebOfflineBundle.ps1' ([regex]::Escape("'$pkg'")) "make lists install-script package $pkg"
}

Section 'Entry points and carried files'
Assert-Match 'install.cmd' 'Install-DshWebOffline\.ps1' 'install.cmd calls the installer'
Assert-Match 'install.cmd' 'nvm' 'install.cmd explains how to fix a missing node'
Assert-Match 'upgrade.cmd' 'Upgrade-DshWebOffline\.ps1' 'upgrade.cmd calls the upgrade script'
Assert-Match 'upgrade.cmd' '-Rollback' 'upgrade.cmd mentions rollback'
Assert-Match 'Make-DshWebOfflineBundle.ps1' 'UPGRADE-BRIEF\.md' 'make carries UPGRADE-BRIEF.md into the bundle'
Assert-Match 'Make-DshWebOfflineBundle.ps1' 'Verify-DshWebBundle\.ps1' 'make carries the verify script, so the target can check the USB copy'
Assert-Match 'Make-DshWebOfflineBundle.ps1' "'Install-DshWebOffline\.ps1'" 'make carries the installer into the bundle'

foreach ($required in @('Install-DshWebOffline.ps1', 'Upgrade-DshWebOffline.ps1', 'Verify-DshWebBundle.ps1',
                        'install.cmd', 'upgrade.cmd', 'Make-DshWebOfflineBundle.ps1',
                        'BUILD.md', 'UPGRADE.md', 'UPGRADE-BRIEF.md', 'Test-DshWebOfflineScripts.ps1')) {
    if (Test-Path (Join-Path $bundleDir $required)) { Pass "$required present" } else { Fail "$required is missing from $bundleDir" }
}
foreach ($doc in @('OFFLINE-CAPABILITIES.md', 'LLM-ENDPOINT.md', 'WEB-SURFACE.md')) {
    $docPath = Join-Path (Join-Path $bundleDir 'docs') $doc
    if (Test-Path $docPath) { Pass "docs\$doc present" } else { Fail "docs\$doc is missing - the air-gapped host has no other source for it" }
}
Assert-Match 'BUILD.md' 'npmcache' 'BUILD.md documents the npmcache build mode'
Assert-Match 'BUILD.md' 'Verify-DshWebBundle\.ps1' 'BUILD.md points at the one-command verification'

Section 'Repository registration'
$resolvedRepoRoot = $RepoRoot
if (-not $resolvedRepoRoot) { $resolvedRepoRoot = Split-Path -Parent $bundleDir }
$readmePath = Join-Path $resolvedRepoRoot 'README.md'
if (-not (Test-Path $readmePath)) {
    Fail "README.md not found at $readmePath (pass -RepoRoot)"
} else {
    $readme = Get-Content -Path $readmePath -Raw
    if ($readme -match 'dsh-web-offline') { Pass 'README.md registers the dsh-web-offline package' }
    else { Fail "README.md does not mention dsh-web-offline - add it to the package table" }
    # Anchors into the openclaw package are owned by Test-OpenClawOfflineScripts.ps1;
    # this checker only insists that none of them point at this package.
    if ($readme -match '\[[^\]]*\]\(dsh-web-offline/[^)]*#L\d+') {
        Fail 'README.md uses #L anchors into dsh-web-offline; this checker does not verify those, so cite the files without line anchors'
    }
    # Traps 20/22/23 must stay documented: the README is the only place the next package
    # author will read about them. Asserted by content marker rather than by the Chinese
    # table numbering, so this file stays pure ASCII (a deliverable requirement).
    $trapMarkers = @(
        @{ Name = 'platform-package naming (trap 20)'; Marker = 'sqlite-vec-windows-x64' },
        @{ Name = 'null env vars on a Unix build host (trap 22)'; Marker = '$residueHome' },
        @{ Name = 'empty $PSScriptRoot (trap 23)'; Marker = 'MyInvocation.MyCommand.Path' }
    )
    foreach ($trap in $trapMarkers) {
        if ($readme -match [regex]::Escape($trap.Marker)) { Pass "README documents $($trap.Name)" }
        else { Fail "README no longer documents $($trap.Name) - the trap table lost an entry this package depends on" }
    }
}

# Guard against silent contract shrinkage: the table above is the whole point of this
# script, so a suspiciously small number of assertions is itself a failure.
Section 'Platform-pattern self-test'
# Extract the SHIPPED patterns and classify the real upstream naming shapes against them. This
# is the check that catches an over-narrow acceptance pattern: sherpa-onnx-win-x64 uses the
# 'win' shorthand, and a '(win32|windows)-x64' pattern wrongly rejects it as a foreign package
# (measured: the first end-to-end build failed on exactly that). Testing the extracted pattern
# - rather than a copy of it - is what makes this guard real.
$makeText = Read-Source 'Make-DshWebOfflineBundle.ps1'
$platformMatch = [regex]::Match($makeText, "\`$PlatformPattern\s*=\s*'([^']+)'")
$winMatch = [regex]::Match($makeText, "\`$Win32X64Pattern\s*=\s*'([^']+)'")
if (-not $platformMatch.Success -or -not $winMatch.Success) {
    Fail 'could not extract $PlatformPattern/$Win32X64Pattern from Make - the self-test cannot run'
} else {
    $platformRe = $platformMatch.Groups[1].Value
    $win32Re = $winMatch.Groups[1].Value
    $before = $script:failures.Count
    foreach ($other in @('Install-DshWebOffline.ps1', 'Upgrade-DshWebOffline.ps1', 'Verify-DshWebBundle.ps1')) {
        $text = Read-Source $other
        if ($text -match [regex]::Escape($platformRe)) { Pass "$other ships the same `$PlatformPattern" }
        else { Fail "$other declares a different `$PlatformPattern than Make" }
        if ($text -match [regex]::Escape($win32Re)) { Pass "$other ships the same `$Win32X64Pattern" }
        else { Fail "$other declares a different `$Win32X64Pattern than Make" }
    }
    # Shapes that MUST be accepted as this-very-platform (every one of them has been seen in a
    # real dependency tree).
    $mustBeWin = @('@koromix/koffi-win32-x64', '@img/sharp-win32-x64', '@vscode/ripgrep-win32-x64',
                   'sherpa-onnx-win-x64', '@deepseek-ai/libreoffice-kit-win32-x64',
                   'node-addon-require-builtin-win32-x64-msvc', 'sqlite-vec-windows-x64')
    foreach ($name in $mustBeWin) {
        if ($name -notmatch $platformRe) { Fail "$name is not recognised as a platform package at all" }
        elseif ($name -notmatch $win32Re) { Fail "$name is wrongly classified as a FOREIGN platform package" }
    }
    # Shapes that MUST be rejected (a tree holding these cannot run on the target).
    $mustBeForeign = @('koffi-darwin-arm64', '@esbuild/darwin-arm64', '@rollup/rollup-linux-x64-gnu',
                       '@img/sharp-libvips-darwin-x64', 'sherpa-onnx-linux-x64')
    foreach ($name in $mustBeForeign) {
        if ($name -notmatch $platformRe) { Fail "$name is not recognised as a platform package (it would slip through)" }
        elseif ($name -match $win32Re) { Fail "$name is wrongly accepted as win32-x64" }
    }
    if ($script:failures.Count -eq $before) {
        Pass "platform patterns classify all $($mustBeWin.Count + $mustBeForeign.Count) known naming shapes correctly"
    }
}

Section 'Definition order'
# $scriptDir must be resolved BEFORE anything uses it. openclaw's build once shipped the
# cwd-independent -OutDir default ahead of the $scriptDir assignment, and the script died with
# "the variable '$scriptDir' cannot be retrieved" - a textual assertion catches that.
$makeSource = Read-Source 'Make-DshWebOfflineBundle.ps1'
$scriptDirAt = $makeSource.IndexOf('$scriptDir = $PSScriptRoot')
# Single-quoted on purpose: in a double-quoted string PowerShell would EXPAND $OutDir and
# $scriptDir here instead of searching for the literal text.
$outDirAt = $makeSource.IndexOf('if (-not $OutDir) { $OutDir = Join-Path $scriptDir')
if ($scriptDirAt -lt 0) { Fail 'Make no longer assigns $scriptDir from $PSScriptRoot' }
elseif ($outDirAt -lt 0) { Fail 'Make no longer derives the default -OutDir from $scriptDir (cwd-independent build)' }
elseif ($outDirAt -lt $scriptDirAt) { Fail 'Make uses $scriptDir for -OutDir BEFORE it is assigned - the script will fail on first run' }
else { Pass 'Make resolves $scriptDir before deriving the default -OutDir' }

Section 'Assertion guard'
if ($script:assertions -lt 40) { Fail "only $($script:assertions) cross-file assertions ran - the contract table shrank unexpectedly" }
else { Pass "$($script:assertions) cross-file assertions ran" }

Section 'Result'
if ($failures.Count -eq 0) {
    Write-Host 'All checks passed.' -ForegroundColor Green
    exit 0
}
Write-Host "$($failures.Count) check(s) failed:" -ForegroundColor Red
foreach ($f in $failures) { Write-Host "  - $f" -ForegroundColor Red }
exit 1
