<#
.SYNOPSIS
  Makes "Audition15-Transfer.zip" from the Adobe Audition 1.5 that is already
  installed on this Windows PC, for the "Audition 1.5" Mac app to import.

.DESCRIPTION
  Only ever reads version 1.5: its install folder, its own settings and its
  Visual C++ 2003 runtime files. Nothing in the install is changed.

  The package holds your licensed copy and your personal settings. It is for
  your own Mac only. Do not upload it anywhere public, and never commit it to
  this repository (the .gitignore blocks it).

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tools\package-install.ps1
#>
param(
    # 64-bit Windows keeps 32-bit programs in "Program Files (x86)"; 32-bit Windows has only "Program Files".
    [string]$InstallDir = $(if (${env:ProgramFiles(x86)}) { Join-Path ${env:ProgramFiles(x86)} 'Adobe\Audition 1.5' }
                            else { Join-Path $env:ProgramFiles 'Adobe\Audition 1.5' }),
    [string]$OutFile = (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Audition15-Transfer.zip'),
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$utf8NoBom = New-Object System.Text.UTF8Encoding $false

function Write-Text([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText($Path, $Text, $utf8NoBom)
}

# Appends one exported .reg file to another, keeping a single header line.
function Add-RegFile([string]$Target, [string]$Extra) {
    $unicode = [Text.Encoding]::Unicode
    $extraText = [IO.File]::ReadAllText($Extra, $unicode)
    $extraText = $extraText -replace '^Windows Registry Editor Version 5\.00\r?\n', ''
    if (Test-Path -LiteralPath $Target) {
        $text = [IO.File]::ReadAllText($Target, $unicode).TrimEnd() + "`r`n`r`n" + $extraText.TrimStart()
    }
    else {
        $text = "Windows Registry Editor Version 5.00`r`n`r`n" + $extraText.TrimStart()
    }
    [IO.File]::WriteAllText($Target, $text, $unicode)
    Remove-Item -LiteralPath $Extra -Force
}

# --- 1. Make sure this really is 1.5 ----------------------------------------
$exe = Join-Path $InstallDir 'Audition.exe'
if (-not (Test-Path -LiteralPath $exe)) { throw "Audition.exe not found in '$InstallDir'." }
$info = (Get-Item -LiteralPath $exe).VersionInfo
if ($info.ProductVersion -notlike '1.5*') {
    throw "'$exe' reports version '$($info.ProductVersion)', not 1.5. Refusing to package it."
}
if ((Test-Path -LiteralPath $OutFile) -and -not $Force) {
    throw "'$OutFile' already exists. Move it away or pass -Force."
}

$stage = Join-Path $env:TEMP ('Audition15-Transfer-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $stage, "$stage\app", "$stage\runtime", "$stage\appdata", "$stage\registry"

try {
    # --- 2. The program folder, exactly as installed -------------------------
    & robocopy.exe $InstallDir "$stage\app" /E /COPY:DAT /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "Copying the install folder failed (robocopy exit $LASTEXITCODE)." }
    # A program of 2004 run without administrator rights has what it writes to
    # its own folder kept in "VirtualStore" by Windows. Those newer files win.
    $relative = $InstallDir -replace '^[A-Za-z]:\\', ''
    $virtualApp = Join-Path $env:LOCALAPPDATA (Join-Path 'VirtualStore' $relative)
    if (Test-Path -LiteralPath $virtualApp) {
        & robocopy.exe $virtualApp "$stage\app" /E /COPY:DAT /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
        if ($LASTEXITCODE -ge 8) { throw "Copying the program's VirtualStore files failed (robocopy exit $LASTEXITCODE)." }
    }

    # --- 3. Visual C++ 2003 runtime the program was built against ------------
    $sys32bit = if (Test-Path "$env:WINDIR\SysWOW64") { "$env:WINDIR\SysWOW64" } else { "$env:WINDIR\System32" }
    $runtime = @()
    foreach ($pattern in 'msvcr71.dll', 'msvcp71.dll', 'mfc71*.dll') {
        Get-ChildItem -Path $sys32bit -Filter $pattern -File -ErrorAction SilentlyContinue | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination "$stage\runtime"
            $runtime += $_.Name
        }
    }

    # --- 4. Per-user settings files -------------------------------------------
    $appData = Join-Path $env:APPDATA 'Adobe\Audition\1.5'
    $appDataCount = 0
    if (Test-Path -LiteralPath $appData) {
        & robocopy.exe $appData "$stage\appdata" /E /COPY:DAT /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
        if ($LASTEXITCODE -ge 8) { throw "Copying the settings folder failed (robocopy exit $LASTEXITCODE)." }
        $appDataCount = @(Get-ChildItem "$stage\appdata" -Recurse -File).Count
    }

    # --- 5. Registry: only the Audition 1.5 branches --------------------------
    $hklm = if (Test-Path 'HKLM:\SOFTWARE\WOW6432Node\Adobe\Audition\1.5') { 'HKLM\SOFTWARE\WOW6432Node\Adobe\Audition\1.5' }
            elseif (Test-Path 'HKLM:\SOFTWARE\Adobe\Audition\1.5') { 'HKLM\SOFTWARE\Adobe\Audition\1.5' }
            else { $null }
    $regFiles = @()
    if ($hklm) {
        & reg.exe export $hklm "$stage\registry\hklm.reg" /y | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Exporting $hklm failed." }
        $regFiles += 'hklm.reg'
    }
    # The installer's own record of this copy (its Add/Remove Programs entry).
    # Audition 1.5 keeps the name and serial number it was installed with
    # there, and reports "The product not installed properly" without it.
    $installKey = $null
    foreach ($uninstallRoot in 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
                               'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall') {
        if (-not (Test-Path $uninstallRoot)) { continue }
        $installKey = Get-ChildItem $uninstallRoot -ErrorAction SilentlyContinue |
            Where-Object { $_.GetValue('DisplayName') -eq 'Adobe Audition 1.5' } |
            Select-Object -First 1
        if ($installKey) { break }
    }
    # Settings Windows kept in "VirtualStore" for the same reason, as if written where the program meant.
    foreach ($virtualKey in 'HKCU\Software\Classes\VirtualStore\MACHINE\SOFTWARE\WOW6432Node\Adobe\Audition\1.5',
                            'HKCU\Software\Classes\VirtualStore\MACHINE\SOFTWARE\Adobe\Audition\1.5') {
        if (-not (Test-Path ('Registry::' + $virtualKey))) { continue }
        & reg.exe export $virtualKey "$stage\registry\virtual.tmp" /y | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Exporting the VirtualStore settings failed.' }
        $unicode = [Text.Encoding]::Unicode
        $virtualText = [IO.File]::ReadAllText("$stage\registry\virtual.tmp", $unicode)
        $virtualText = $virtualText -replace '(?mi)^\[HKEY_CURRENT_USER\\Software\\Classes\\VirtualStore\\MACHINE\\', '[HKEY_LOCAL_MACHINE\'
        [IO.File]::WriteAllText("$stage\registry\virtual.tmp", $virtualText, $unicode)
        Add-RegFile "$stage\registry\hklm.reg" "$stage\registry\virtual.tmp"
        if ($regFiles -notcontains 'hklm.reg') { $regFiles += 'hklm.reg' }
    }

    $hasInstallRecord = $false
    if ($installKey) {
        & reg.exe export $installKey.Name "$stage\registry\install-record.tmp" /y | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Exporting the install record failed.' }
        Add-RegFile "$stage\registry\hklm.reg" "$stage\registry\install-record.tmp"
        if ($regFiles -notcontains 'hklm.reg') { $regFiles += 'hklm.reg' }
        $hasInstallRecord = $true
    }
    else {
        Write-Warning 'No install record for Adobe Audition 1.5 was found. Audition may refuse to start on the Mac.'
    }

    # 64-bit Windows files these keys for 32-bit programs under "WOW6432Node".
    # Store them under the plain path as well, so Audition finds them whichever
    # of the two places the Mac's Windows layer shows it.
    $hklmFile = "$stage\registry\hklm.reg"
    if (Test-Path -LiteralPath $hklmFile) {
        $unicode = [Text.Encoding]::Unicode
        $text = [IO.File]::ReadAllText($hklmFile, $unicode)
        $body = $text -replace '^Windows Registry Editor Version 5\.00\r?\n', ''
        # Each key under both paths: from 64-bit Windows the plain path is added,
        # from 32-bit Windows (plain path only) the WOW6432Node one, which the
        # Mac's 64-bit Windows layer shows a 32-bit program.
        $wow = '(?mi)^\[HKEY_LOCAL_MACHINE\\SOFTWARE\\WOW6432Node\\'
        $plain = '(?mi)^\[HKEY_LOCAL_MACHINE\\SOFTWARE\\(?!WOW6432Node\\)'
        $mirror = ''
        if ($body -match $wow) {
            $mirror += ((($body -split '(?m)^(?=\[)') | Where-Object { $_ -match $wow }) -join '') -replace $wow, '[HKEY_LOCAL_MACHINE\SOFTWARE\'
        }
        if ($body -match $plain) {
            $mirror += "`r`n" + (((($body -split '(?m)^(?=\[)') | Where-Object { $_ -match $plain }) -join '') -replace $plain, '[HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\')
        }
        if ($mirror.Trim()) {
            [IO.File]::WriteAllText($hklmFile, $text.TrimEnd() + "`r`n`r`n" + $mirror.Trim() + "`r`n", $unicode)
        }
    }

    $hkcuPs = 'HKCU:\Software\Adobe\Audition\1.5'
    if (Test-Path $hkcuPs) {
        & reg.exe export 'HKCU\Software\Adobe\Audition\1.5' "$stage\registry\hkcu.reg" /y | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Exporting the per-user settings failed.' }
        $regFiles += 'hkcu.reg'
    }

    # --- 6. Folders the saved settings expect to exist ------------------------
    # (temp folders and the settings folder as recorded under this Windows user)
    $dirs = New-Object System.Collections.Generic.List[string]
    $dataAlias = ''
    if (Test-Path $hkcuPs) {
        $settings = Get-Item "$hkcuPs\Settings" -ErrorAction SilentlyContinue
        if ($settings) {
            foreach ($name in $settings.GetValueNames()) {
                $value = $settings.GetValue($name)
                if ($name -like 'TempDir*' -and $value -is [string] -and $value -match '^[A-Za-z]:\\') { $dirs.Add($value.TrimEnd('\')) }
            }
        }
        $state = Get-Item "$hkcuPs\State" -ErrorAction SilentlyContinue
        if ($state) {
            $value = $state.GetValue('Data')
            if ($value -is [string] -and $value -match '^[A-Za-z]:\\') { $dataAlias = $value.TrimEnd('\') }
        }
    }
    Write-Text "$stage\dirs.txt" ((($dirs | Select-Object -Unique) -join "`n") + "`n")
    Write-Text "$stage\appdata-path.txt" ($dataAlias + "`n")

    # --- 7. Manifest -----------------------------------------------------------
    $appFiles = @(Get-ChildItem "$stage\app" -Recurse -File)
    $manifest = [ordered]@{
        format         = 2
        installRecord  = $hasInstallRecord
        product        = 'Adobe Audition'
        productVersion = $info.ProductVersion
        fileVersion    = $info.FileVersion
        created        = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        installDir     = $InstallDir
        appFiles       = $appFiles.Count
        appBytes       = ($appFiles | Measure-Object Length -Sum).Sum
        exeSha256      = (Get-FileHash -LiteralPath "$stage\app\Audition.exe" -Algorithm SHA256).Hash.ToLower()
        runtime        = $runtime
        settingsFiles  = $appDataCount
        registry       = $regFiles
    }
    Write-Text "$stage\manifest.json" (($manifest | ConvertTo-Json) + "`n")

    # --- 8. Zip (tar.exe writes Mac-friendly forward-slash paths) -------------
    if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force }
    & tar.exe -a -c -f $OutFile -C $stage .
    if ($LASTEXITCODE -ne 0) { throw "Creating the zip failed (tar exit $LASTEXITCODE)." }

    $zip = Get-Item -LiteralPath $OutFile
    'Audition 1.5 transfer package created.'
    "  Version        : $($info.FileVersion)"
    "  Program files  : $($appFiles.Count)"
    "  Runtime files  : $($runtime -join ', ')"
    "  Settings files : $appDataCount"
    "  Registry files : $($regFiles -join ', ')"
    "  Install record : $(if ($hasInstallRecord) { 'included (name and serial as installed)' } else { 'NOT FOUND' })"
    "  Output         : $($zip.FullName)  ($([math]::Round($zip.Length / 1MB, 1)) MB)"
}
finally {
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
}
