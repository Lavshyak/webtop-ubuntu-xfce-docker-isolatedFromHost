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

# 5. пересоздаём контейнер из сохранённого образа с новым compose
Write-Host "Пересоздаю сервис webtop из образа $imageRef ..." -ForegroundColor Cyan
Invoke-Docker @('compose', '-f', $ComposePath, '-f', $OverridePath, 'up', '-d', '--force-recreate', 'webtop')

Write-Host 'Готово.' -ForegroundColor Green
Write-Host ("Образ: " + $imageRef)
Write-Host ("Compose: " + $ComposePath)
Write-Host ("Override: " + $OverridePath)
