[CmdletBinding()]
param(
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string]$Version,

    [string]$Inventory,
    [string]$KeyPath = (Join-Path $env:USERPROFILE '.ssh\netbird-receivers_ed25519'),
    [string]$CompatibilityKeyPath,
    [string[]]$BoxName,
    [int]$ReconnectTimeoutSeconds = 480,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$scriptDirectory = Split-Path -Parent $PSCommandPath
if ([string]::IsNullOrWhiteSpace($Inventory)) { $Inventory = Join-Path $scriptDirectory 'boxes.csv' }
if ([string]::IsNullOrWhiteSpace($CompatibilityKeyPath)) { $CompatibilityKeyPath = Join-Path $scriptDirectory '.secrets\netbird-receivers_rsa' }
$helperScript = Join-Path $scriptDirectory 'receiver-netbird-update.sh'
$initScript = Join-Path $scriptDirectory 'netbird-init-openatv.sh'
$xzWrapperScript = Join-Path $scriptDirectory 'netbird-lowflash-xz-wrapper.sh'
$tarWrapperScript = Join-Path $scriptDirectory 'netbird-lowflash-wrapper.sh'
$logDirectory = Join-Path $scriptDirectory 'logs'

if ([string]::IsNullOrWhiteSpace($Version)) {
    Write-Host 'Neueste stabile NetBird-Version ermitteln...' -ForegroundColor Cyan
    try {
        $release = Invoke-RestMethod `
            -UseBasicParsing `
            -Uri 'https://api.github.com/repos/netbirdio/netbird/releases/latest' `
            -Headers @{ 'User-Agent' = 'NetBird-OpenATV-Updater' }
        $Version = ([string]$release.tag_name).TrimStart('v')
    }
    catch {
        throw "Die neueste NetBird-Version konnte nicht ermittelt werden. Gib sie ersatzweise mit -Version an. $($_.Exception.Message)"
    }

    if ($Version -notmatch '^\d+\.\d+\.\d+$') {
        throw "GitHub hat eine unerwartete Versionsangabe geliefert: $Version"
    }
    Write-Host "Ermittelte stabile Version: $Version" -ForegroundColor Green
}

$cacheDirectory = Join-Path $scriptDirectory ".cache\netbird\$Version"

foreach ($command in @('ssh.exe', 'scp.exe')) {
    if (-not (Get-Command $command -ErrorAction SilentlyContinue)) {
        throw "$command wurde nicht gefunden. Installiere zuerst den Windows OpenSSH-Client."
    }
}

foreach ($path in @($Inventory, $KeyPath, $helperScript, $initScript, $xzWrapperScript, $tarWrapperScript)) {
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Erforderliche Datei fehlt: $path"
    }
}

$boxes = @(Import-Csv -LiteralPath $Inventory)
if ($BoxName) {
    $boxes = @($boxes | Where-Object { $BoxName -contains $_.Name })
}
if ($boxes.Count -eq 0) {
    throw 'Keine passenden Boxen in der Inventarliste gefunden.'
}

New-Item -ItemType Directory -Force -Path $cacheDirectory, $logDirectory | Out-Null
$runStamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$resultFile = Join-Path $logDirectory "receiver-update-$runStamp.csv"
$results = [System.Collections.Generic.List[object]]::new()

$sshOptions = @(
    '-i', $KeyPath,
    '-o', 'BatchMode=yes',
    '-o', 'ConnectTimeout=12',
    '-o', 'ServerAliveInterval=10',
    '-o', 'ServerAliveCountMax=3',
    '-o', 'StrictHostKeyChecking=accept-new',
    '-o', 'PubkeyAcceptedAlgorithms=+ssh-rsa'
)
if (Test-Path -LiteralPath $CompatibilityKeyPath) {
    $sshOptions += @('-i', $CompatibilityKeyPath)
}

function Invoke-ReceiverSsh {
    param(
        [Parameter(Mandatory)] [string]$IP,
        [Parameter(Mandatory)] [string]$Command
    )

    # Windows PowerShell wandelt Text auf stderr (z. B. die normale
    # SSH-Meldung zu einem neuen Host-Key) bei ErrorActionPreference=Stop in
    # eine Ausnahme um. Fuer native SSH-Aufrufe entscheidet ausschliesslich
    # der Exitcode; dadurch koennen fehlende Schluessel sauber als
    # SSH_SETUP_REQUIRED protokolliert werden.
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & ssh.exe @sshOptions "root@$IP" $Command 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
    [pscustomobject]@{
        ExitCode = $exitCode
        Output   = ($output -join "`n")
    }
}

function Get-NetBirdPackage {
    param([Parameter(Mandatory)] [string]$Package)

    $assetName = "netbird_${Version}_linux_${Package}.tar.gz"
    $assetPath = Join-Path $cacheDirectory $assetName
    $checksumsPath = Join-Path $cacheDirectory "netbird_${Version}_checksums.txt"
    $baseUrl = "https://github.com/netbirdio/netbird/releases/download/v$Version"

    if (-not (Test-Path -LiteralPath $checksumsPath)) {
        Write-Host "Pruefsummen fuer NetBird $Version herunterladen..." -ForegroundColor Cyan
        Invoke-WebRequest -UseBasicParsing -Uri "$baseUrl/netbird_${Version}_checksums.txt" -OutFile $checksumsPath
    }

    if (-not (Test-Path -LiteralPath $assetPath)) {
        Write-Host "$assetName herunterladen..." -ForegroundColor Cyan
        Invoke-WebRequest -UseBasicParsing -Uri "$baseUrl/$assetName" -OutFile $assetPath
    }

    $checksumLine = Get-Content -LiteralPath $checksumsPath | Where-Object { $_ -match "\s+$([regex]::Escape($assetName))$" } | Select-Object -First 1
    if (-not $checksumLine) {
        throw "Keine Pruefsumme fuer $assetName gefunden."
    }

    $expectedHash = ($checksumLine -split '\s+')[0].ToLowerInvariant()
    $actualHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $assetPath).Hash.ToLowerInvariant()
    if ($actualHash -ne $expectedHash) {
        Remove-Item -LiteralPath $assetPath -Force
        throw "Pruefsumme fuer $assetName stimmt nicht. Die Datei wurde geloescht."
    }

    return $assetPath
}

function Get-NetBirdXzPackage {
    param([Parameter(Mandatory)] [string]$Package)

    $officialArchive = Get-NetBirdPackage -Package $Package
    # Keep the decoder memory footprint small on receivers running Enigma2 and NetBird.
    $xzDirectory = Join-Path $cacheDirectory "lowflash-2m-$Package"
    $xzPath = Join-Path $xzDirectory "netbird_${Version}_linux_${Package}.xz"
    $binaryHashPath = "$xzPath.sha256"

    if ((Test-Path -LiteralPath $xzPath) -and (Test-Path -LiteralPath $binaryHashPath)) {
        $cachedBinaryHash = (Get-Content -LiteralPath $binaryHashPath -Raw).Trim().ToLowerInvariant()
        if ($cachedBinaryHash -match '^[0-9a-f]{64}$') {
            return [pscustomobject]@{
                Path       = $xzPath
                BinaryHash = $cachedBinaryHash
            }
        }
    }

    $sevenZip = $null
    $sevenZipCommand = Get-Command '7z.exe' -ErrorAction SilentlyContinue
    if ($sevenZipCommand) {
        $sevenZip = $sevenZipCommand.Source
    }
    elseif (Test-Path -LiteralPath 'C:\Program Files\7-Zip\7z.exe') {
        $sevenZip = 'C:\Program Files\7-Zip\7z.exe'
    }
    if (-not $sevenZip) {
        throw 'Fuer Low-Flash-XZ-Updates wird 7-Zip benoetigt. Installiere 7-Zip unter C:\Program Files\7-Zip.'
    }

    Write-Host "Low-Flash-XZ-Paket fuer $Package erzeugen..." -ForegroundColor Cyan
    New-Item -ItemType Directory -Force -Path $xzDirectory | Out-Null
    $stagingDirectory = Join-Path $xzDirectory 'staging'
    if (Test-Path -LiteralPath $stagingDirectory) {
        Remove-Item -LiteralPath $stagingDirectory -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $stagingDirectory | Out-Null

    try {
        & $sevenZip x -y "-o$stagingDirectory" $officialArchive | Out-Null
        if ($LASTEXITCODE -ne 0) { throw '7-Zip konnte das offizielle gzip-Archiv nicht entpacken.' }

        $tarPath = Get-ChildItem -LiteralPath $stagingDirectory -Filter '*.tar' | Select-Object -First 1 -ExpandProperty FullName
        if (-not $tarPath) { throw 'Das entpackte NetBird-TAR-Archiv wurde nicht gefunden.' }

        $binaryDirectory = Join-Path $stagingDirectory 'binary'
        New-Item -ItemType Directory -Force -Path $binaryDirectory | Out-Null
        & $sevenZip x -y "-o$binaryDirectory" $tarPath 'netbird' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw '7-Zip konnte die NetBird-Binaerdatei nicht aus dem TAR-Archiv entpacken.' }

        $binaryPath = Join-Path $binaryDirectory 'netbird'
        if (-not (Test-Path -LiteralPath $binaryPath)) { throw 'Die NetBird-Binaerdatei fehlt im offiziellen Archiv.' }
        $binaryHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $binaryPath).Hash.ToLowerInvariant()

        if (Test-Path -LiteralPath $xzPath) { Remove-Item -LiteralPath $xzPath -Force }
        & $sevenZip a -txz -mx=9 -md=2m $xzPath $binaryPath | Out-Null
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $xzPath)) {
            throw '7-Zip konnte das Low-Flash-XZ-Paket nicht erzeugen.'
        }
        Set-Content -LiteralPath $binaryHashPath -Value $binaryHash -Encoding ASCII
    }
    finally {
        if (Test-Path -LiteralPath $stagingDirectory) {
            Remove-Item -LiteralPath $stagingDirectory -Recurse -Force
        }
    }

    return [pscustomobject]@{
        Path       = $xzPath
        BinaryHash = $binaryHash
    }
}

function Add-Result {
    param($Box, [string]$Architecture, [string]$OldVersion, [string]$Status, [string]$Details)

    $results.Add([pscustomobject]@{
        Time         = (Get-Date).ToString('s')
        Name         = $Box.Name
        IP           = $Box.IP
        Architecture = $Architecture
        OldVersion   = $OldVersion
        Target       = $Version
        Status       = $Status
        Details      = $Details
    })
    $results | Export-Csv -NoTypeInformation -Encoding UTF8 -LiteralPath $resultFile
}

Write-Host "NetBird $Version wird fuer $($boxes.Count) Box(en) vorbereitet." -ForegroundColor Cyan
Write-Host 'Die Boxen werden bewusst nacheinander aktualisiert.' -ForegroundColor Yellow

foreach ($box in $boxes) {
    $architecture = $null
    $oldVersion = $null
    $installMode = 'standard'

    Write-Host ''
    Write-Host "[$($box.Name)] $($box.IP)" -ForegroundColor Cyan

    if ([string]$box.Connected -eq 'False') {
        Write-Warning 'NetBird meldet den Peer als offline; Update wird bis zum naechsten Lauf zurueckgestellt.'
        Add-Result -Box $box -Architecture 'unbekannt' -OldVersion ([string]$box.Version) -Status 'DEFERRED_OFFLINE' -Details 'NetBird meldet den Peer als offline'
        continue
    }

    try {
        $probe = Invoke-ReceiverSsh -IP $box.IP -Command "uname -m; opkg print-architecture 2>/dev/null || true; if [ -f /usr/lib/netbird-runtime/netbird.xz ]; then echo LOWFLASH_XZ_MODE; elif [ -f /usr/lib/netbird-runtime/netbird.tar.gz ]; then echo LOWFLASH_TAR_MODE; fi; /usr/bin/netbird version 2>/dev/null || true"
        if ($probe.ExitCode -ne 0) {
            Write-Warning 'SSH ist noch nicht eingerichtet oder durch eine Policy gesperrt. Box wird zurueckgestellt.'
            Add-Result -Box $box -Architecture 'unbekannt' -OldVersion ([string]$box.Version) -Status 'SSH_SETUP_REQUIRED' -Details $probe.Output
            continue
        }

        $architecture = if ($probe.Output -match '(?m)^armv7l\s*$') {
            'armv6'
        }
        elseif ($probe.Output -match '(?m)^aarch64\s*$') {
            'arm64'
        }
        elseif ($probe.Output -match '(?m)^x86_64\s*$') {
            'amd64'
        }
        elseif ($probe.Output -match '(?m)^mips\s*$' -and $probe.Output -match 'mips32el|mipsel') {
            'mipsle_hardfloat'
        }
        else {
            throw "Unbekannte Architektur:`n$($probe.Output)"
        }

        $versionMatches = [regex]::Matches($probe.Output, '(?m)^\d+\.\d+\.\d+\s*$')
        $oldVersion = if ($versionMatches.Count -gt 0) {
            $versionMatches[$versionMatches.Count - 1].Value.Trim()
        }
        elseif ($probe.Output -match '(?m)^LOWFLASH_(?:XZ|TAR)_MODE\s*$' -and [string]$box.Version -match '^\d+\.\d+\.\d+$') {
            [string]$box.Version
        }
        else {
            'unbekannt'
        }

        if ($probe.Output -match '(?m)^LOWFLASH_XZ_MODE\s*$') {
            $installMode = 'lowflash-xz'
        }
        elseif ($probe.Output -match '(?m)^LOWFLASH_TAR_MODE\s*$') {
            $installMode = 'lowflash-tar'
        }

        Write-Host "Architektur: $architecture; installiert: $oldVersion; Modus: $installMode" -ForegroundColor Gray
        if (-not $Force -and $oldVersion -eq $Version) {
            Write-Host 'Bereits aktuell, wird uebersprungen.' -ForegroundColor Green
            Add-Result -Box $box -Architecture $architecture -OldVersion $oldVersion -Status 'SKIPPED' -Details 'Bereits aktuell'
            continue
        }

        $binaryHash = ''
        if ($installMode -eq 'lowflash-xz') {
            $xzPackage = Get-NetBirdXzPackage -Package $architecture
            $archive = $xzPackage.Path
            $binaryHash = $xzPackage.BinaryHash
            $remoteArchivePath = '/tmp/netbird-update.xz'
        }
        elseif ($installMode -eq 'lowflash-tar') {
            $archive = Get-NetBirdPackage -Package $architecture
            $remoteArchivePath = '/tmp/netbird-update.tar.gz'
            & scp.exe -O @sshOptions $tarWrapperScript "root@$($box.IP):/tmp/netbird-lowflash-tar-wrapper.sh"
            if ($LASTEXITCODE -ne 0) {
                throw 'Upload des Low-Flash-TAR-Starters fehlgeschlagen.'
            }
        }
        else {
            $archive = Get-NetBirdPackage -Package $architecture
            $remoteArchivePath = '/tmp/netbird-update.tar.gz'
        }

        Write-Host 'Archiv, Dienststeuerung und Update-Helfer uebertragen...'
        $localArchiveHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $archive).Hash.ToLowerInvariant()
        $remoteArchive = Invoke-ReceiverSsh -IP $box.IP -Command "sha256sum '$remoteArchivePath' 2>/dev/null || true"
        $remoteArchiveIsComplete = $remoteArchive.ExitCode -eq 0 -and $remoteArchive.Output -match "(?im)^$([regex]::Escape($localArchiveHash))\s+"

        if ($remoteArchiveIsComplete) {
            Write-Host 'Vollstaendiges, bereits uebertragenes Archiv wird wiederverwendet.' -ForegroundColor Green
        }
        else {
            $previousPreference = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                & scp.exe -O @sshOptions $archive "root@$($box.IP):$remoteArchivePath"
                $scpExitCode = $LASTEXITCODE
            }
            finally {
                $ErrorActionPreference = $previousPreference
            }

            if ($scpExitCode -ne 0) {
                # Bei langsamen MIPS-Boxen kann die SSH-Verbindung direkt nach
                # dem letzten Byte abbrechen. Eine identische SHA-256-Summe ist
                # in diesem Fall verlaesslicher als der scp-Rueckgabecode.
                $remoteArchive = Invoke-ReceiverSsh -IP $box.IP -Command "sha256sum '$remoteArchivePath' 2>/dev/null || true"
                $remoteArchiveIsComplete = $remoteArchive.ExitCode -eq 0 -and $remoteArchive.Output -match "(?im)^$([regex]::Escape($localArchiveHash))\s+"
                if (-not $remoteArchiveIsComplete) {
                    throw 'Upload des NetBird-Archivs fehlgeschlagen und die entfernte Datei ist nicht vollstaendig.'
                }
                Write-Warning 'SSH wurde nach dem Upload getrennt; das Archiv ist laut SHA-256 dennoch vollstaendig.'
            }
        }
        & scp.exe -O @sshOptions $helperScript "root@$($box.IP):/tmp/netbird-receiver-update.sh"
        if ($LASTEXITCODE -ne 0) {
            throw 'Upload des Update-Helfers fehlgeschlagen.'
        }
        & scp.exe -O @sshOptions $initScript "root@$($box.IP):/tmp/netbird-init-openatv.sh"
        if ($LASTEXITCODE -ne 0) {
            throw 'Upload der NetBird-Dienststeuerung fehlgeschlagen.'
        }

        if ($installMode -eq 'lowflash-xz') {
            & scp.exe -O @sshOptions $xzWrapperScript "root@$($box.IP):/tmp/netbird-lowflash-xz-wrapper.sh"
            if ($LASTEXITCODE -ne 0) {
                throw 'Upload des Low-Flash-XZ-Starters fehlgeschlagen.'
            }
        }

        $schedule = Invoke-ReceiverSsh -IP $box.IP -Command "chmod 700 /tmp/netbird-receiver-update.sh /tmp/netbird-init-openatv.sh && cp /tmp/netbird-init-openatv.sh /etc/init.d/netbird && chmod 755 /etc/init.d/netbird && sh /tmp/netbird-receiver-update.sh '$Version' '$binaryHash'"
        if ($schedule.ExitCode -ne 0 -or $schedule.Output -notmatch 'UPDATE_SCHEDULED') {
            throw "Update konnte nicht geplant werden: $($schedule.Output)"
        }

        Write-Host 'NetBird wird neu gestartet; auf die Rueckkehr der Box warten...'
        $deadline = (Get-Date).AddSeconds($ReconnectTimeoutSeconds)
        $verified = $false
        $lastOutput = ''
        do {
            Start-Sleep -Seconds 10
            $check = Invoke-ReceiverSsh -IP $box.IP -Command "/usr/bin/netbird version 2>/dev/null; netbird status 2>/dev/null; cat /tmp/netbird-update-result.log 2>/dev/null || true"
            $lastOutput = $check.Output
            $expectedResult = if ($installMode -like 'lowflash-*') { 'UPDATE_READY' } else { 'UPDATE_OK' }
            if (
                $check.ExitCode -eq 0 -and
                $check.Output -match "(?m)^Daemon version:\s+$([regex]::Escape($Version))\s*$" -and
                $check.Output -match 'Management:\s+Connected' -and
                $check.Output -match "(?m)^$expectedResult\s*:\s+$([regex]::Escape($Version))\s*$"
            ) {
                if ($installMode -like 'lowflash-*') {
                    $confirm = Invoke-ReceiverSsh -IP $box.IP -Command 'touch /tmp/netbird-update-confirmed'
                    if ($confirm.ExitCode -eq 0) {
                        $finishDeadline = (Get-Date).AddSeconds(35)
                        do {
                            Start-Sleep -Seconds 5
                            $finishCheck = Invoke-ReceiverSsh -IP $box.IP -Command 'cat /tmp/netbird-update-result.log 2>/dev/null || true'
                            if ($finishCheck.Output -match "(?m)^UPDATE_OK:\s+$([regex]::Escape($Version))\s*$") {
                                $verified = $true
                                break
                            }
                        } while ((Get-Date) -lt $finishDeadline)
                    }
                }
                else {
                    $verified = $true
                }
                if ($verified) { break }
            }
        } while ((Get-Date) -lt $deadline)

        if (-not $verified) {
            throw "Box kam nicht verifiziert zurueck. Letzte Ausgabe: $lastOutput"
        }

        Write-Host "UPDATE_OK: $oldVersion -> $Version" -ForegroundColor Green
        Add-Result -Box $box -Architecture $architecture -OldVersion $oldVersion -Status 'OK' -Details 'Management Connected'
    }
    catch {
        Write-Warning $_.Exception.Message
        $architectureForResult = if ([string]::IsNullOrWhiteSpace($architecture)) { 'unbekannt' } else { $architecture }
        $oldVersionForResult = if ([string]::IsNullOrWhiteSpace($oldVersion)) { 'unbekannt' } else { $oldVersion }
        Add-Result -Box $box -Architecture $architectureForResult -OldVersion $oldVersionForResult -Status 'FAILED' -Details $_.Exception.Message
    }
}

Write-Host ''
Write-Host "Ergebnisdatei: $resultFile" -ForegroundColor Cyan
$results | Format-Table Name, IP, Architecture, OldVersion, Target, Status -AutoSize

if ($results.Status -contains 'FAILED') {
    exit 1
}
