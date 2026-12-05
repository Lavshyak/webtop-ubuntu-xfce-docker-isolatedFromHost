#requires -Version 5.1
<#
.SYNOPSIS
    Собирает итоговый docker-compose.yaml из docker-compose-source.yaml и mountings.yaml.

.DESCRIPTION
    Берёт базовый docker-compose-source.yaml (со всеми комментариями, "как есть") и
    дополняет секцию volumes каждого сервиса монтированиями из mountings.yaml.

    Для каждого хостового пути из mountings.yaml:
      * добавляется обычное монтирование  <host>:<to>;
      * для каждого пути из exclude добавляется перекрывающее монтирование из
        именованного тома (exclude_to.volume) с subpath = exclude_to.subpath + exclude-item.
        Это нужно, чтобы "исключённые" каталоги (node_modules, .git, dist и т.п.)
        НЕ брались с хоста, а подменялись содержимым тома.

    Итоговый файл полностью перегенерируется из источника при каждом запуске,
    сам docker-compose-source.yaml никогда не изменяется.

.PARAMETER SourcePath
    Путь к docker-compose-source.yaml. По умолчанию — рядом со скриптом.

.PARAMETER MountingsPath
    Путь к mountings.yaml. По умолчанию — рядом со скриптом.

.PARAMETER OutputPath
    Куда писать результат. По умолчанию — docker-compose.yaml рядом со скриптом.

.PARAMETER KeepBackslashes
    Не заменять '\' на '/' в хостовых путях (по умолчанию '\' заменяется на '/',
    так надёжнее парсится docker compose на Windows).

.EXAMPLE
    ./make-docker-compose.ps1

.EXAMPLE
    ./make-docker-compose.ps1 -OutputPath ./docker-compose.yaml -KeepBackslashes
#>
[CmdletBinding()]
param(
    [string]$SourcePath,
    [string]$MountingsPath,
    [string]$OutputPath,
    [switch]$KeepBackslashes
)

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $SourcePath)    { $SourcePath    = Join-Path $scriptDir 'docker-compose-source.yaml' }
if (-not $MountingsPath) { $MountingsPath = Join-Path $scriptDir 'mountings.yaml' }
if (-not $OutputPath)    { $OutputPath    = Join-Path $scriptDir 'docker-compose.yaml' }


# --- вспомогательные функции -------------------------------------------------

# Снимает кавычки и хвостовой inline-комментарий с YAML-скаляра.
function ConvertFrom-YamlScalar {
    param([string]$Value)
    $v = $Value.Trim()

    if ($v.StartsWith("'")) {
        $end = $v.IndexOf("'", 1)
        if ($end -ge 0) { return $v.Substring(1, $end - 1).Replace("''", "'") }
    }
    if ($v.StartsWith('"')) {
        $end = $v.IndexOf('"', 1)
        if ($end -ge 0) { return $v.Substring(1, $end - 1) }
    }

    $idx = $v.IndexOf(' #')
    if ($idx -ge 0) { $v = $v.Substring(0, $idx) }
    return $v.Trim()
}

# Экранирование значения для одинарной YAML-строки.
function ConvertTo-YamlSingleQuoted {
    param([string]$Value)
    return "'" + $Value.Replace("'", "''") + "'"
}

function Add-Insert {
    param($Map, [int]$Index, $Lines)
    if (-not $Map.ContainsKey($Index)) {
        $Map[$Index] = [System.Collections.Generic.List[string]]::new()
    }
    foreach ($l in $Lines) { $Map[$Index].Add($l) }
}

# --- разбор mountings.yaml ---------------------------------------------------
# Ожидается фиксированная структура (отступ = 2 пробела):
#   mountings:
#     <service>:
#       <host-path>:
#         to: '<container-path>'
#         exclude:
#           - <name>
#         exclude_to:
#           volume: <volume-name>
#           subpath: <subpath-in-volume>
function Read-Mountings {
    param([string]$Path)

    $lines = Get-Content -LiteralPath $Path -Encoding utf8
    $result = [ordered]@{}
    $inMountings = $false
    $currentService = $null
    $currentEntry = $null

    foreach ($raw in $lines) {
        $line = $raw.TrimEnd()
        if ($line -eq '' -or $line.TrimStart().StartsWith('#')) { continue }

        $indent = $line.Length - $line.TrimStart().Length
        $trim = $line.Trim()

        if ($indent -eq 0) {
            $inMountings = ($trim -eq 'mountings:')
            continue
        }
        if (-not $inMountings) { continue }

        switch ($indent) {
            2 {
                # имя сервиса
                $currentService = $trim -replace ':$', ''
                if (-not $result.Contains($currentService)) {
                    $result[$currentService] = [System.Collections.Generic.List[object]]::new()
                }
                $currentEntry = $null
            }
            4 {
                # хостовый путь -> новая запись
                $hostPath = $trim -replace ':$', ''
                $currentEntry = [ordered]@{
                    host       = $hostPath
                    to         = $null
                    exclude    = [System.Collections.Generic.List[string]]::new()
                    exclude_to = $null
                }
                $result[$currentService].Add($currentEntry)
            }
            6 {
                if ($null -eq $currentEntry) { break }
                if ($trim -match '^to:\s*(.+)$') {
                    $currentEntry.to = ConvertFrom-YamlScalar $matches[1]
                }
                elseif ($trim -match '^exclude_to:\s*$') {
                    $currentEntry.exclude_to = [ordered]@{ volume = $null; subpath = $null }
                }
                elseif ($trim -match '^volume:\s*(.+)$') {
                    if ($currentEntry.exclude_to) { $currentEntry.exclude_to.volume = ConvertFrom-YamlScalar $matches[1] }
                }
                elseif ($trim -match '^subpath:\s*(.+)$') {
                    if ($currentEntry.exclude_to) { $currentEntry.exclude_to.subpath = ConvertFrom-YamlScalar $matches[1] }
                }
            }
            8 {
                if (-not $currentEntry) { break }
                if ($trim -match '^-\s*(.+)$') {
                    # элемент списка exclude
                    $currentEntry.exclude.Add((ConvertFrom-YamlScalar $matches[1]))
                }
                elseif ($trim -match '^volume:\s*(.+)$') {
                    if ($currentEntry.exclude_to) { $currentEntry.exclude_to.volume = ConvertFrom-YamlScalar $matches[1] }
                }
                elseif ($trim -match '^subpath:\s*(.+)$') {
                    if ($currentEntry.exclude_to) { $currentEntry.exclude_to.subpath = ConvertFrom-YamlScalar $matches[1] }
                }
            }
        }
    }
    return $result
}

# --- основная логика ---------------------------------------------------------

if (-not (Test-Path -LiteralPath $SourcePath))    { throw "Не найден источник: $SourcePath" }
if (-not (Test-Path -LiteralPath $MountingsPath)) { throw "Не найден mountings: $MountingsPath" }

$srcLines = [System.Collections.Generic.List[string]]::new()
foreach ($l in (Get-Content -LiteralPath $SourcePath -Encoding utf8)) { $srcLines.Add($l) }

$mounts = Read-Mountings -Path $MountingsPath

# Генерируем строки монтирований для каждого сервиса.
$generated = [ordered]@{}
$usedVolumes = [System.Collections.Generic.List[string]]::new()

foreach ($svc in $mounts.Keys) {
    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $mounts[$svc]) {
        if (-not $entry.to) {
            throw "В mountings.yaml у сервиса '$svc' для '$($entry.host)' не задан 'to'."
        }

        $hostPathNorm = if ($KeepBackslashes) { $entry.host } else { $entry.host -replace '\\', '/' }
        $mount = "$hostPathNorm`:$($entry.to)"
        $list.Add('      - ' + (ConvertTo-YamlSingleQuoted $mount))

        if ($entry.exclude_to -and $entry.exclude_to.volume) {
            $vol = $entry.exclude_to.volume
            if (-not $usedVolumes.Contains($vol)) { $usedVolumes.Add($vol) }

            $baseSub = if ($entry.exclude_to.subpath) { $entry.exclude_to.subpath } else { $entry.to }
            foreach ($ex in $entry.exclude) {
                # В mountings.yaml слеш в конце означает КАТАЛОГ, без слеша — ФАЙЛ.
                $isDir = $ex.EndsWith('/')
                $name  = $ex.Trim().Trim('/')
                if ([string]::IsNullOrEmpty($name)) { continue }

                $target = $entry.to.TrimEnd('/') + '/' + $name
                # trailing slash в subpath сохраняем как признак каталога: его читает
                # webtop-snapshot.ps1, чтобы создать каталог (mkdir) или файл (touch).
                $sub = $baseSub.Trim('/') + '/' + $name
                if ($isDir) { $sub += '/' }

                $list.Add('      - type: volume')
                $list.Add("        source: $vol")
                $list.Add("        target: $target")
                $list.Add('        volume:')
                $list.Add("          subpath: $sub")
            }
        }
    }
    $generated[$svc] = $list
}

# --- сканируем источник: границы сервисов и строки volumes -------------------
$inServices = $false
$curSvc = $null
$svcStart = @{}
$svcEnd = @{}
$svcVolLine = @{}

for ($i = 0; $i -lt $srcLines.Count; $i++) {
    $line = $srcLines[$i]

    if (-not $inServices) {
        if ($line -match '^services:\s*$') { $inServices = $true }
        continue
    }

    # top-level ключ -> блок services закончился
    if ($line -match '^[^\s#]') {
        if ($curSvc) { $svcEnd[$curSvc] = $i - 1 }
        $inServices = $false
        $curSvc = $null
        continue
    }
    # заголовок сервиса (ровно 2 пробела)
    if ($line -match '^  ([^\s#][^:]*):\s*(#.*)?$') {
        if ($curSvc) { $svcEnd[$curSvc] = $i - 1 }
        $curSvc = $matches[1]
        $svcStart[$curSvc] = $i
        continue
    }
    # ключ volumes внутри сервиса (4 пробела)
    if ($curSvc -and $line -match '^    volumes:\s*(#.*)?$') {
        $svcVolLine[$curSvc] = $i
    }
}
if ($inServices -and $curSvc) { $svcEnd[$curSvc] = $srcLines.Count - 1 }

# --- планируем вставки в секции сервисов -------------------------------------
$insertAfter = @{}
$updatedServices = [System.Collections.Generic.List[string]]::new()

foreach ($svc in $generated.Keys) {
    if ($generated[$svc].Count -eq 0) { continue }
    if (-not $svcStart.ContainsKey($svc)) {
        Write-Warning "Сервис '$svc' из mountings.yaml не найден в $([System.IO.Path]::GetFileName($SourcePath)) — пропущен."
        continue
    }
    $updatedServices.Add($svc)

    if ($svcVolLine.ContainsKey($svc)) {
        Add-Insert $insertAfter $svcVolLine[$svc] $generated[$svc]
    }
    else {
        $block = [System.Collections.Generic.List[string]]::new()
        $block.Add('    volumes:')
        foreach ($e in $generated[$svc]) { $block.Add($e) }
        Add-Insert $insertAfter $svcEnd[$svc] $block
    }
}

# --- регистрируем используемые именованные тома в top-level volumes ----------
$appendTail = [System.Collections.Generic.List[string]]::new()

if ($usedVolumes.Count -gt 0) {
    $volHeaderIdx = -1
    for ($i = 0; $i -lt $srcLines.Count; $i++) {
        if ($srcLines[$i] -match '^volumes:\s*$') { $volHeaderIdx = $i; break }
    }

    # уже объявленные тома (2 пробела внутри top-level volumes)
    $declared = [System.Collections.Generic.List[string]]::new()
    if ($volHeaderIdx -ge 0) {
        for ($i = $volHeaderIdx + 1; $i -lt $srcLines.Count; $i++) {
            $line = $srcLines[$i]
            if ($line -match '^[^\s#]') { break }
            if ($line -match '^  ([^\s#][^:]*):') { $declared.Add($matches[1]) }
        }
    }

    $newVolLines = [System.Collections.Generic.List[string]]::new()
    foreach ($vol in $usedVolumes) {
        if (-not $declared.Contains($vol)) { $newVolLines.Add("  $vol`:") }
    }

    if ($newVolLines.Count -gt 0) {
        if ($volHeaderIdx -ge 0) {
            Add-Insert $insertAfter $volHeaderIdx $newVolLines
        }
        else {
            $appendTail.Add('volumes:')
            foreach ($v in $newVolLines) { $appendTail.Add($v) }
        }
    }
}

# --- сборка результата -------------------------------------------------------
$out = [System.Collections.Generic.List[string]]::new()
for ($i = 0; $i -lt $srcLines.Count; $i++) {
    $out.Add($srcLines[$i])
    if ($insertAfter.ContainsKey($i)) {
        foreach ($l in $insertAfter[$i]) { $out.Add($l) }
    }
}
foreach ($l in $appendTail) { $out.Add($l) }

$text = ($out -join [Environment]::NewLine) + [Environment]::NewLine
[System.IO.File]::WriteAllText($OutputPath, $text, (New-Object System.Text.UTF8Encoding($false)))

Write-Host "Собрано: $OutputPath" -ForegroundColor Green
if ($updatedServices.Count -gt 0) {
    Write-Host ("Обновлены сервисы: " + ($updatedServices -join ', '))
}
if ($usedVolumes.Count -gt 0) {
    Write-Host ("Использованы тома: " + ($usedVolumes -join ', '))
}
