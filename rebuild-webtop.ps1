#requires -Version 5.1
<#
.SYNOPSIS
    Одним запуском пересобирает docker-compose.yaml и пересоздаёт контейнер webtop из снимка.

.DESCRIPTION
    Последовательно вызывает:
      1. make-docker-compose.ps1  — собирает новый docker-compose.yaml из
                                    docker-compose-source.yaml и mountings.yaml;
      2. webtop-snapshot.ps1      — сохраняет контейнер в образ и пересоздаёт его
                                    из снимка (с -SkipRegenerate, т.к. compose уже собран).

    Если любой шаг падает — скрипт останавливается и возвращает код 1.

.PARAMETER ContainerName
    Имя контейнера (по умолчанию webtop-hgf-ai). Прокидывается в webtop-snapshot.ps1.

.PARAMETER ImageRepository
    Имя образа без тега (по умолчанию webtop-hgf-ai). Прокидывается в webtop-snapshot.ps1.

.PARAMETER Tag
    Тег образа. По умолчанию — метка времени. Прокидывается в webtop-snapshot.ps1.

.PARAMETER KeepBackslashes
    Прокидывается в make-docker-compose.ps1 (не заменять '\' на '/' в хостовых путях).

.PARAMETER NoUp
    Прокидывается в webtop-snapshot.ps1 (только снимок и override, без пересоздания).

.PARAMETER KeepRunning
    Прокидывается в webtop-snapshot.ps1 (не останавливать контейнер перед commit).

.EXAMPLE
    ./rebuild-webtop.ps1

.EXAMPLE
    ./rebuild-webtop.ps1 -Tag nightly -NoUp
#>
[CmdletBinding()]
param(
    [string]$ContainerName = 'webtop-hgf-ai',
    [string]$ImageRepository = 'webtop-hgf-ai',
    [string]$Tag = (Get-Date -Format 'yyyyMMdd-HHmmss'),
    [switch]$KeepBackslashes,
    [switch]$NoUp,
    [switch]$KeepRunning
)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

$makeScript = Join-Path $scriptDir 'make-docker-compose.ps1'
$snapScript = Join-Path $scriptDir 'webtop-snapshot.ps1'

foreach ($f in @($makeScript, $snapScript)) {
    if (-not (Test-Path -LiteralPath $f)) { throw "Не найден скрипт: $f" }
}

try {
    Write-Host '=== Шаг 1/2: сборка docker-compose.yaml ===' -ForegroundColor Magenta
    $makeArgs = @{}
    if ($KeepBackslashes) { $makeArgs['KeepBackslashes'] = $true }
    & $makeScript @makeArgs

    Write-Host '=== Шаг 2/2: снимок контейнера и пересоздание ===' -ForegroundColor Magenta
    $snapArgs = @{
        ContainerName   = $ContainerName
        ImageRepository = $ImageRepository
        Tag             = $Tag
        SkipRegenerate  = $true
    }
    if ($NoUp)        { $snapArgs['NoUp'] = $true }
    if ($KeepRunning) { $snapArgs['KeepRunning'] = $true }
    & $snapScript @snapArgs
}
catch {
    Write-Host ("ОШИБКА: " + $_.Exception.Message) -ForegroundColor Red
    exit 1
}

Write-Host 'Все шаги выполнены успешно.' -ForegroundColor Green
