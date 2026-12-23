#requires -Version 5.1
<#
.SYNOPSIS
    Сохраняет состояние контейнера webtop в образ и пересоздаёт его из этого образа,
    используя новый (сгенерированный) docker-compose.

.DESCRIPTION
    Сценарий:
      1. (опц.) Пересобирает docker-compose.yaml через make-docker-compose.ps1.
      2. Останавливает контейнер (если запущен) — чтобы снимок был согласованным.
      3. docker commit — сохраняет контейнер в образ <repo>:<tag> (+ тег latest).
      4. Пишет docker-compose.override.yaml, который подменяет образ сервиса webtop
         на сохранённый снимок (генерируемый docker-compose.yaml при этом не трогается).
      5. docker compose up -d --force-recreate webtop — пересоздаёт контейнер из
         сохранённого образа, но уже с новыми монтированиями из docker-compose.yaml.

    Итог: вы получаете ровно тот же контейнер (установленные пакеты и т.п.), но
    пересозданный на новом docker-compose.

.PARAMETER ContainerName
    Имя контейнера. По умолчанию webtop-hgf-ai.

.PARAMETER ImageRepository
    Имя образа без тега. По умолчанию webtop-hgf-ai.

.PARAMETER Tag
    Тег образа. По умолчанию — метка времени (yyyyMMdd-HHmmss).

.PARAMETER ComposePath
    Базовый compose-файл. По умолчанию docker-compose.yaml рядом со скриптом.

.PARAMETER OverridePath
    Файл override. По умолчанию docker-compose.override.yaml рядом со скриптом.

.PARAMETER SkipRegenerate
    Не вызывать make-docker-compose.ps1 (использовать уже существующий docker-compose.yaml).

.PARAMETER NoUp
    Только сохранить образ и записать override, не пересоздавать контейнер.

.PARAMETER KeepRunning
    Не останавливать контейнер перед commit (по умолчанию он останавливается).

.EXAMPLE
    ./webtop-snapshot.ps1

.EXAMPLE
    ./webtop-snapshot.ps1 -Tag my-snapshot -NoUp
#>
[CmdletBinding()]
param(
    [string]$ContainerName = 'webtop-hgf-ai',
    [string]$ImageRepository = 'webtop-hgf-ai',
    [string]$Tag = (Get-Date -Format 'yyyyMMdd-HHmmss'),
    [string]$ComposePath,
    [string]$OverridePath,
    [switch]$SkipRegenerate,
    [switch]$NoUp,
    [switch]$KeepRunning
)

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ComposePath)  { $ComposePath  = Join-Path $scriptDir 'docker-compose.yaml' }
if (-not $OverridePath) { $OverridePath = Join-Path $scriptDir 'docker-compose.override.yaml' }

# --- вспомогательные функции -------------------------------------------------

function Invoke-Docker {
    param([Parameter(Mandatory)][string[]]$Arguments)
    Write-Verbose ('docker ' + ($Arguments -join ' '))
    & docker @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw ("docker " + ($Arguments -join ' ') + " завершился с кодом $LASTEXITCODE")
    }
}

# Оборачивает аргумент в одинарные кавычки для передачи в sh -c.
function ConvertTo-ShQuoted {
    param([string]$Value)
    return "'" + $Value.Replace("'", "'\''") + "'"
}

# Docker требует, чтобы путь в volume.subpath УЖЕ существовал в томе. Но по задумке
# эти пути создавать руками не нужно — создаём их сами одноразовым контейнером:
# каталоги через mkdir -p, файлы через touch (см. признак trailing slash).
function Initialize-VolumeSubpaths {
    param([Parameter(Mandatory)][string[]]$ComposeFiles)

    # 1) собираем пары: ключ тома -> список нужных subpath (с признаком каталог/файл).
    #    trailing slash в subpath означает каталог (см. make-docker-compose.ps1).
    $pairs = [ordered]@{}
    $curSource = $null
    foreach ($f in $ComposeFiles) {
        if (-not (Test-Path -LiteralPath $f)) { continue }
        foreach ($line in (Get-Content -LiteralPath $f -Encoding utf8)) {
            if ($line -match '^\s*source:\s*(?<s>\S+)\s*$') {
                $curSource = $Matches['s']
            }
            elseif ($curSource -and $curSource -match '^[A-Za-z0-9_.-]+$' -and $line -match '^\s*subpath:\s*(?<p>\S+)\s*$') {
                $sub = $Matches['p']
                if (-not $pairs.Contains($curSource)) {
                    $pairs[$curSource] = [System.Collections.Generic.List[object]]::new()
                }
                $known = $false
                foreach ($e in $pairs[$curSource]) { if ($e.sub -eq $sub) { $known = $true; break } }
                if (-not $known) {
                    $pairs[$curSource].Add([pscustomobject]@{ sub = $sub; isDir = $sub.EndsWith('/') })
                }
            }
        }
    }
    if ($pairs.Count -eq 0) { return }

    # 2) узнаём реальные имена томов (compose добавляет префикс проекта).
    #    Берём нормализованный вывод `docker compose config` (YAML без комментариев),
    #    чтобы не ловить проблему JSON с ключами, различающимися регистром.
    $nameMap = @{}
    $composeArgs = @('compose')
    foreach ($f in $ComposeFiles) { $composeArgs += @('-f', $f) }
    $composeArgs += @('config')
    $yaml = (& docker @composeArgs 2>$null | Out-String)

    if ($LASTEXITCODE -eq 0 -and $yaml) {
        $inVolumes = $false
        $curKey = $null
        foreach ($line in ($yaml -split "`r?`n")) {
            if ($line -match '^volumes:\s*$') { $inVolumes = $true; $curKey = $null; continue }
            if ($inVolumes -and $line -match '^[^\s#]') { $inVolumes = $false; continue }
            if (-not $inVolumes) { continue }
            if ($line -match '^  ([^\s:]+):\s*$') { $curKey = $Matches[1] }
            elseif ($curKey -and $line -match '^\s+name:\s*(\S+)\s*$') { $nameMap[$curKey] = $Matches[1] }
        }
    }

    # 3) готовим содержимое томов: каталоги -> mkdir -p, файлы -> touch
    foreach ($key in $pairs.Keys) {
        $volName = if ($nameMap.ContainsKey($key)) { $nameMap[$key] } else { $key }
        $mp = '/vol'

        $mkdirPaths = [System.Collections.Generic.List[string]]::new()
        $touchPaths = [System.Collections.Generic.List[string]]::new()
        foreach ($item in $pairs[$key]) {
            $full = $mp + '/' + $item.sub.Trim('/')
            if ($item.isDir) {
                if (-not $mkdirPaths.Contains($full)) { $mkdirPaths.Add($full) }
            }
            else {
                $slash  = $full.LastIndexOf('/')
                $parent = if ($slash -gt 0) { $full.Substring(0, $slash) } else { $mp }
                if (-not $mkdirPaths.Contains($parent)) { $mkdirPaths.Add($parent) }
                if (-not $touchPaths.Contains($full)) { $touchPaths.Add($full) }
            }
        }

        $ops = @()
        # чиним неверный тип (файл на месте каталога и наоборот), чтобы не падать на остатках
        foreach ($d in $mkdirPaths) {
            $qd = ConvertTo-ShQuoted $d
            $ops += "[ -f $qd ] && rm -f $qd"
        }
        foreach ($tp in $touchPaths) {
            $qt = ConvertTo-ShQuoted $tp
            $ops += "[ -d $qt ] && rm -rf $qt"
        }
        if ($mkdirPaths.Count -gt 0) { $ops += 'mkdir -p ' + (($mkdirPaths | ForEach-Object { ConvertTo-ShQuoted $_ }) -join ' ') }
        if ($touchPaths.Count -gt 0) { $ops += 'touch ' + (($touchPaths | ForEach-Object { ConvertTo-ShQuoted $_ }) -join ' ') }
        if ($ops.Count -eq 0) { continue }

        $script = $ops -join '; '
        Write-Host "Готовлю содержимое тома '$volName' ..." -ForegroundColor Cyan
        Invoke-Docker -Arguments @('run', '--rm', '-v', "${volName}:${mp}", 'alpine', 'sh', '-c', $script)
    }
}

# Внешние тома (external: true) compose сам не создаёт — на чистой машине
# `docker compose up` упал бы на отсутствующем томе. Создаём недостающие:
# `docker volume create` идемпотентен (для существующего тома — no-op).
function Initialize-ComposeVolumes {
    param([Parameter(Mandatory)][string[]]$ComposeFiles)

    # реальные имена томов (с учётом name/префикса проекта) берём из
    # нормализованного вывода `docker compose config`
    $composeArgs = @('compose')
    foreach ($f in $ComposeFiles) { $composeArgs += @('-f', $f) }
    $composeArgs += @('config')
    $yaml = (& docker @composeArgs 2>$null | Out-String)
    if ($LASTEXITCODE -ne 0 -or -not $yaml) { return }

    $inVolumes = $false
    $curKey = $null
    $names = [ordered]@{}
    foreach ($line in ($yaml -split "`r?`n")) {
        if ($line -match '^volumes:\s*$') { $inVolumes = $true; $curKey = $null; continue }
        if ($inVolumes -and $line -match '^[^\s#]') { $inVolumes = $false; $curKey = $null; continue }
        if (-not $inVolumes) { continue }
        if ($line -match '^  ([^\s:]+):\s*$') {
            $curKey = $Matches[1]
            $names[$curKey] = $curKey
        }
        elseif ($curKey -and $line -match '^\s+name:\s*(\S+)\s*$') {
            $names[$curKey] = $Matches[1]
        }
    }

    foreach ($key in $names.Keys) {
        $volName = $names[$key]
        Write-Host "Проверяю том '$volName' ..." -ForegroundColor Cyan
        Invoke-Docker -Arguments @('volume', 'create', $volName) | Out-Null
    }
}

# --- проверки ----------------------------------------------------------------

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    throw 'docker не найден в PATH.'
}

# 1. (опц.) пересобираем новый docker-compose.yaml
if (-not $SkipRegenerate) {
    $generator = Join-Path $scriptDir 'make-docker-compose.ps1'
    if (Test-Path -LiteralPath $generator) {
        Write-Host 'Пересобираю docker-compose.yaml ...' -ForegroundColor Cyan
        & $generator
        if ($LASTEXITCODE -ne 0) { throw "make-docker-compose.ps1 завершился с кодом $LASTEXITCODE" }
    }
    else {
        Write-Warning "Не найден $generator — использую существующий $ComposePath."
    }
}

if (-not (Test-Path -LiteralPath $ComposePath)) {
    throw "Не найден compose-файл: $ComposePath"
}

# 2. проверяем контейнер и его статус
$status = (& docker inspect --format '{{.State.Status}}' $ContainerName 2>$null | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrEmpty($status)) {
    throw "Контейнер '$ContainerName' не найден."
}
Write-Host "Контейнер '$ContainerName' найден (статус: $status)." -ForegroundColor Cyan

# 3. останавливаем контейнер (для согласованного снимка) и сохраняем его в образ
if ($status -eq 'running' -and -not $KeepRunning) {
    Write-Host "Останавливаю контейнер '$ContainerName' ..." -ForegroundColor Cyan
    Invoke-Docker @('stop', $ContainerName)
}

$imageRef = "${ImageRepository}:${Tag}"
Write-Host "Сохраняю контейнер в образ $imageRef ..." -ForegroundColor Cyan
Invoke-Docker @('commit', $ContainerName, $imageRef)

# заодно помечаем как latest, чтобы было удобно ссылаться
Invoke-Docker @('tag', $imageRef, "${ImageRepository}:latest")

# 4. пишем override, который подменяет образ сервиса webtop на сохранённый снимок
$override = @"
# Автоматически создано webtop-snapshot.ps1 — не редактируйте вручную.
# Подменяет образ сервиса webtop на сохранённый снимок контейнера.
services:
  webtop:
    image: $imageRef
"@
[System.IO.File]::WriteAllText($OverridePath, $override + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "Записан override: $OverridePath" -ForegroundColor Green

if ($NoUp) {
    Write-Host 'Ключ -NoUp: контейнер не пересоздаю.' -ForegroundColor Yellow
    Write-Host ("Готово. Образ: $imageRef")
    return
}

# 5. готовим тома/subpath'ы и пересоздаём контейнер из сохранённого образа с новым compose
Initialize-ComposeVolumes -ComposeFiles @($ComposePath, $OverridePath)
Initialize-VolumeSubpaths -ComposeFiles @($ComposePath, $OverridePath)
Write-Host "Пересоздаю сервис webtop из образа $imageRef ..." -ForegroundColor Cyan
Invoke-Docker @('compose', '-f', $ComposePath, '-f', $OverridePath, 'up', '-d', '--force-recreate', 'webtop')

Write-Host 'Готово.' -ForegroundColor Green
Write-Host ("Образ: " + $imageRef)
Write-Host ("Compose: " + $ComposePath)
Write-Host ("Override: " + $OverridePath)
