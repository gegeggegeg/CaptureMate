# install.ps1 -- installs the OrCAD Capture engine for Claude.
# Run through install.bat (it asks for administrator rights first).
#
#   1. copies the engine (Tcl files, empty design template, parts cache) to the
#      engine folder; Claude may only edit designs inside that folder
#   2. writes zzOrcadAiInit.tcl into Capture's capAutoLoad folder so the engine
#      starts with Capture
#   3. points you to the .mcpb in this package to install in the Claude desktop app
param(
    [string]$EngineDir,
    [string]$CadenceDir = 'C:\Cadence\SPB_22.1'
)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

function Say([string]$m) { Write-Host $m }
function Fail([string]$m) { Write-Host ''; Write-Host "安裝失敗：$m" -ForegroundColor Red; exit 1 }

Say '=== OrCAD Capture 引擎 for Claude 安裝程式 ==='
Say ''

# ---------------------------------------------------------------- engine folder
if (-not $EngineDir) {
    Say '引擎資料夾：引擎程式放在這裡，而且 Claude 只能修改這個資料夾（含子資料夾）裡的 .DSN。'
    Say '請用專門放「設計副本」的資料夾，不要選放正式設計的地方。'
    $in = Read-Host '引擎資料夾 [直接按 Enter = C:\CaptureMate]'
    if ([string]::IsNullOrWhiteSpace($in)) { $EngineDir = 'C:\CaptureMate' } else { $EngineDir = $in.Trim().Trim('"') }
}
try { $EngineDir = [System.IO.Path]::GetFullPath($EngineDir).TrimEnd('\') } catch { Fail "無效的路徑：$EngineDir" }
if ($EngineDir -match '[\[\]\{\}\*\?]') { Fail "資料夾路徑不能含有 [ ] { } * ? 這些字元：$EngineDir" }
if ($EngineDir.Length -le 3) { Fail '不能用整個磁碟（例如 D:\）當引擎資料夾，否則 Claude 可以修改整個磁碟上的設計。' }

# ------------------------------------------------------------- Cadence folder
$capAuto = Join-Path $CadenceDir 'tools\capture\tclscripts\capAutoLoad'
while (-not (Test-Path $capAuto)) {
    Say "找不到 Capture 的自動載入資料夾：$capAuto"
    $in = Read-Host '請輸入 Cadence 安裝資料夾（例如 C:\Cadence\SPB_22.1），或直接按 Enter 取消'
    if ([string]::IsNullOrWhiteSpace($in)) { Fail '沒有找到 OrCAD Capture 22.1 的安裝位置。' }
    $CadenceDir = $in.Trim().Trim('"')
    $capAuto = Join-Path $CadenceDir 'tools\capture\tclscripts\capAutoLoad'
}

Say ''
Say "引擎資料夾  ：$EngineDir"
Say "Cadence 資料夾：$CadenceDir"
Say ''

# ------------------------------------------------------------- copy the engine
$src = Join-Path $here 'engine'
if (-not (Test-Path (Join-Path $src 'server.tcl'))) { Fail "安裝包不完整：找不到 $src\server.tcl" }
New-Item -ItemType Directory -Force -Path $EngineDir | Out-Null

$tclFiles = Get-ChildItem -Path $src -Filter '*.tcl' -File
$existing = $tclFiles | Where-Object { Test-Path (Join-Path $EngineDir $_.Name) }
if ($existing) {
    $bk = Join-Path $EngineDir ('backup_' + (Get-Date -Format 'yyyyMMdd_HHmmss'))
    New-Item -ItemType Directory -Force -Path $bk | Out-Null
    foreach ($f in $existing) { Copy-Item -Path (Join-Path $EngineDir $f.Name) -Destination $bk -Force }
    Say "已備份舊版引擎檔案到 $bk"
}
foreach ($f in $tclFiles) { Copy-Item -Path $f.FullName -Destination $EngineDir -Force }
Say "已複製 $($tclFiles.Count) 個引擎檔案"

$tplDst = Join-Path $EngineDir '_template\EMPTY.DSN'
if (-not (Test-Path $tplDst)) {
    New-Item -ItemType Directory -Force -Path (Split-Path $tplDst) | Out-Null
    Copy-Item -Path (Join-Path $src '_template\EMPTY.DSN') -Destination $tplDst
    Say '已複製空白設計範本'
}

$cacheSrc = Join-Path $src 'cis_cache.tsv'
$cacheDst = Join-Path $EngineDir 'cis_cache.tsv'
if (Test-Path $cacheDst) {
    Say '零件快取已存在，保留原本的（要更新請叫 Claude 執行 refresh_parts_db）'
} elseif (Test-Path $cacheSrc) {
    Copy-Item -Path $cacheSrc -Destination $cacheDst
    Say '已複製零件快取（之後可叫 Claude 執行 refresh_parts_db 更新）'
} else {
    Say '安裝包沒有零件快取：第一次使用前請叫 Claude 執行 refresh_parts_db'
}

# --------------------------------------------------------- start with Capture
# Tcl paths use forward slashes. The write pattern (Tcl string match, case
# ignored) matches any .DSN inside the engine folder: each backslash is
# escaped so it only matches a real backslash, never another character, so
# a look-alike folder such as C:\CaptureMate_prod is not allowed.
$tclHome = $EngineDir -replace '\\', '/'
$allow = ($EngineDir -replace '\\', '\\') + '\\*.DSN'
$init = Get-Content -Raw -Encoding UTF8 -Path (Join-Path $here 'zzOrcadAiInit.tcl.template')
$init = $init.Replace('@@HOME@@', $tclHome).Replace('@@ALLOW@@', $allow)
$initDst = Join-Path $capAuto 'zzOrcadAiInit.tcl'
try {
    # Capture reads Tcl files in the system code page
    [System.IO.File]::WriteAllText($initDst, $init, [System.Text.Encoding]::Default)
    Say "已設定 Capture 啟動時自動載入引擎：$initDst"
} catch {
    $copy = Join-Path $EngineDir 'zzOrcadAiInit.tcl'
    [System.IO.File]::WriteAllText($copy, $init, [System.Text.Encoding]::Default)
    Fail "無法寫入 $capAuto（$($_.Exception.Message)）。請用系統管理員身分執行 install.bat，或手動把 $copy 複製到該資料夾。"
}

# ------------------------------------------------------------------ finish
Say ''
Say '=== Capture 端安裝完成 ==='
Say ''
Say "Claude 可修改的範圍：$allow"
Say ''
Say '還要做兩件事：'
$mcpb = Get-ChildItem -Path $here -Filter '*.mcpb' -File | Select-Object -First 1
$mcpbName = if ($mcpb) { $mcpb.Name } else { '（安裝包內的 .mcpb）' }
Say "  1. 在 Claude 桌面版安裝擴充套件 $mcpbName（下面會開啟它所在的資料夾，"
Say '     用 Claude 桌面版開啟或拖進設定的擴充套件頁面即可）。'
Say '     已經裝過其他 CaptureMate 套件也沒關係：它們共用同一個引擎，可以同時存在。'
if (Get-Process -Name 'capture' -ErrorAction SilentlyContinue) {
    Say '  2. Capture 正在執行：請重新啟動 Capture，或在它的 Command Window 執行'
    Say "       source {$tclHome/server.tcl}"
    Say "       ::orcadai::serve {$allow}"
} else {
    Say '  2. 開啟 Capture，引擎會自動啟動（Command Window 會顯示 OrCAD engine listening ...）。'
}
Say ''
Say "之後把要讓 Claude 修改的設計副本放在 $EngineDir 底下再開啟。"
if ($mcpb) { Start-Process -FilePath 'explorer.exe' -ArgumentList "/select,`"$($mcpb.FullName)`"" }
