# NXCT: Windows 10/11 x64 installer and manual updates. Run in PowerShell, without elevation.
param([string]$Version = '')

$ErrorActionPreference = 'Stop'
$asset = 'nxct-windows-x86_64.zip'
$repo = 'https://github.com/sxxlxxr/nxct'
$stage = $null
$zip = $null

try {
    if (-not [Environment]::Is64BitOperatingSystem -or
        -not [Environment]::Is64BitProcess -or
        [Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        throw 'поддерживается только Windows 10/11 x64 (64-битный PowerShell)'
    }
    if (-not $env:LOCALAPPDATA) {
        throw 'не найден каталог LOCALAPPDATA'
    }
    if ($Version -and $Version -cnotmatch '^v[0-9]+\.[0-9]+\.[0-9]+$') {
        throw 'версия должна иметь вид vX.Y.Z'
    }

    $release = if ($Version) { "download/$Version" } else { 'latest/download' }
    $base = Join-Path $env:LOCALAPPDATA 'NXCT'
    $versions = Join-Path $base 'versions'
    [void][IO.Directory]::CreateDirectory($versions)
    $stage = Join-Path $base ('.install.' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($stage)
    $archive = Join-Path $stage $asset
    $sums = Join-Path $stage 'SHA256SUMS'

    # Windows PowerShell 5.1 on older systems may not negotiate TLS 1.2 by default.
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Write-Host "NXCT: скачиваю релиз $release..."
    Invoke-WebRequest -Uri "$repo/releases/$release/$asset" -OutFile $archive -UseBasicParsing
    Invoke-WebRequest -Uri "$repo/releases/$release/SHA256SUMS" -OutFile $sums -UseBasicParsing

    $lines = @(Get-Content -LiteralPath $sums | Where-Object {
        $_ -cmatch ('^[0-9a-f]{64}  ' + [regex]::Escape($asset) + '$')
    })
    if ($lines.Count -ne 1) { throw 'контрольная сумма Windows-архива не найдена или неоднозначна' }
    $expected = $lines[0].Substring(0, 64)
    $actual = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash
    if ($actual -cne $expected.ToUpperInvariant()) {
        throw 'контрольная сумма архива не совпадает; установка отменена'
    }

    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $unpacked = Join-Path $stage 'unpacked'
    [void][IO.Directory]::CreateDirectory($unpacked)
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $zip = [IO.Compression.ZipFile]::OpenRead($archive)
    $total = [long]0
    foreach ($entry in $zip.Entries) {
        $name = $entry.FullName
        $parts = $name.TrimEnd('/').Split('/')
        if (-not $name -or $name.Contains('\') -or $name.StartsWith('/') -or
            $name -match '[\x00-\x1f:]' -or
            ($parts | Where-Object { $_ -eq '' -or $_ -eq '.' -or $_ -eq '..' }) -or
            ($name -ne 'version.txt' -and $name -ne 'nxct/' -and
             -not $name.StartsWith('nxct/', [StringComparison]::Ordinal)) -or
            -not $seen.Add($name.TrimEnd('/'))) {
            throw "небезопасный или повторяющийся путь в архиве: $name"
        }
        $kind = ($entry.ExternalAttributes -shr 16) -band 0xF000
        if ($kind -ne 0 -and $kind -ne 0x8000 -and $kind -ne 0x4000) {
            throw "ссылка или особый файл в архиве: $name"
        }
        $directory = $name.EndsWith('/')
        if (($directory -and $kind -eq 0x8000) -or (-not $directory -and $kind -eq 0x4000)) {
            throw "неверный тип файла в архиве: $name"
        }
        $target = Join-Path $unpacked ($name.Replace('/', '\'))
        if ($directory) {
            [void][IO.Directory]::CreateDirectory($target)
            continue
        }
        $total += $entry.Length
        if ($total -gt 700MB) { throw 'распакованный архив слишком большой' }
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        $inputStream = $entry.Open()
        try {
            $outputStream = [IO.File]::Create($target)
            try { $inputStream.CopyTo($outputStream) }
            finally { $outputStream.Dispose() }
        }
        finally { $inputStream.Dispose() }
    }
    $zip.Dispose()
    $zip = $null

    $versionFile = Join-Path $unpacked 'version.txt'
    $installedVersion = if ([IO.File]::Exists($versionFile)) {
        [IO.File]::ReadAllText($versionFile).Trim()
    } else { '' }
    if ($installedVersion -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+$') {
        throw 'в архиве нет корректной версии'
    }
    if ($Version -and $Version -cne "v$installedVersion") {
        throw 'версия внутри архива не совпадает с запрошенной'
    }
    $executable = Join-Path $unpacked 'nxct\nxct.exe'
    $engine = Join-Path $unpacked 'nxct\rqbit.exe'
    if (-not [IO.File]::Exists($executable) -or -not [IO.File]::Exists($engine)) {
        throw 'в архиве нет nxct.exe или rqbit.exe'
    }

    $destination = Join-Path $versions $installedVersion
    if ([IO.Directory]::Exists($destination) -or [IO.File]::Exists($destination)) {
        if (-not [IO.Directory]::Exists($destination) -or
            (([IO.File]::GetAttributes($destination) -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            throw "каталог версии $installedVersion занят посторонним файлом или ссылкой"
        }
        # Re-running the one-liner must never trust a damaged or replaced installation.
        $existing = @(Get-ChildItem -LiteralPath $destination -Force -Recurse | Where-Object {
            -not $_.PSIsContainer
        })
        $fresh = @(Get-ChildItem -LiteralPath $unpacked -Force -Recurse | Where-Object {
            -not $_.PSIsContainer
        })
        if ($existing.Count -ne $fresh.Count) {
            throw "версия $installedVersion уже установлена, но её файлы отличаются от релиза"
        }
        foreach ($file in $fresh) {
            $relative = $file.FullName.Substring($unpacked.Length + 1)
            $other = Join-Path $destination $relative
            if (-not [IO.File]::Exists($other) -or
                (([IO.File]::GetAttributes($other) -band [IO.FileAttributes]::ReparsePoint) -ne 0) -or
                (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash -cne
                (Get-FileHash -LiteralPath $other -Algorithm SHA256).Hash) {
                throw "версия $installedVersion уже установлена, но её файлы отличаются от релиза"
            }
        }
        Write-Host "NXCT: версия $installedVersion уже установлена и проверена."
    } else {
        [IO.Directory]::Move($unpacked, $destination)
        Write-Host "NXCT $installedVersion установлен в $destination"
    }

    Write-Host 'NXCT: запускаю приложение в этом терминале...'
    & (Join-Path $destination 'nxct\nxct.exe')
}
catch {
    Write-Error "NXCT: $($_.Exception.Message)"
}
finally {
    if ($zip) { $zip.Dispose() }
    if ($stage -and [IO.Directory]::Exists($stage)) {
        [IO.Directory]::Delete($stage, $true)
    }
}
