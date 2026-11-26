$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$victoryExe = Join-Path $scriptDir "target\release\victory.exe"
$gameDir = $env:VICTORY_GAME_DIR
if (-not $gameDir) {
    $localGamePath = Join-Path $scriptDir "game-path.txt"
    if (Test-Path $localGamePath) {
        $gameDir = (Get-Content -LiteralPath $localGamePath -Raw).Trim()
    }
}
if (-not $gameDir) {
    Write-Error "Set VICTORY_GAME_DIR or create game-path.txt with your game dump folder."
    exit 1
}
$gameExe = Join-Path $gameDir "game_scarlett_master.exe"

if (-not (Test-Path $victoryExe)) {
    Write-Error "Local victory.exe not found"
    exit 1
}
if (-not (Test-Path $gameExe)) {
    Write-Error "Game not found"
    exit 1
}

# CPU bottleneck optimization (360p + minimal threads)
$env:VICTORY_RENDER_WIDTH = '640'
$env:VICTORY_RENDER_HEIGHT = '360'
$env:VICTORY_MAP_THREADS = '2'
$env:VICTORY_INDIRECT_BATCH = '2'
$env:VICTORY_JOIN_PARTS = '8'
$env:VICTORY_CARD_BUFFERS_MIN_KB = '128'
$env:VICTORY_CARD_STEPS = '1'
$env:VICTORY_CARD_REHASH_RUNS = '1'
$env:VICTORY_UPLOAD_AHEAD = '1'
$env:VICTORY_AMBIENT = '0.2'
$env:VICTORY_AMBIENT_AIR = '0.3'
$env:VICTORY_RELAY = '1'
$env:VICTORY_TEXTURE_NO_WAIT = '1'
$env:VICTORY_THIN = '1'
$env:VICTORY_LOG = 'warn'

Write-Host "Starting with the local build and 360p settings..."
& $victoryExe run $gameExe --execute
