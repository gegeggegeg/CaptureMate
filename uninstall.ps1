# uninstall.ps1 -- stops the OrCAD Capture engine for Claude from starting
# with Capture. The engine folder and your designs are left untouched.
param([string]$CadenceDir = 'C:\Cadence\SPB_22.1')
$ErrorActionPreference = 'Stop'
$capAuto = Join-Path $CadenceDir 'tools\capture\tclscripts\capAutoLoad'
while (-not (Test-Path $capAuto)) {
    Write-Host "找不到 $capAuto"
    $in = Read-Host '請輸入 Cadence 安裝資料夾（例如 C:\Cadence\SPB_22.1），或直接按 Enter 取消'
    if ([string]::IsNullOrWhiteSpace($in)) { exit 1 }
    $CadenceDir = $in.Trim().Trim('"')
    $capAuto = Join-Path $CadenceDir 'tools\capture\tclscripts\capAutoLoad'
}
$f = Join-Path $capAuto 'zzOrcadAiInit.tcl'
if (Test-Path $f) {
    Remove-Item -Path $f -Force
    Write-Host "已移除 $f：重新啟動 Capture 後引擎就不會再自動載入。"
} else {
    Write-Host '沒有找到 zzOrcadAiInit.tcl，引擎原本就沒有設定自動載入。'
}
Write-Host ''
Write-Host '引擎資料夾和裡面的設計都沒有刪除。'
Write-Host '所有 CaptureMate 套件共用這個引擎，移除後它們都無法連到 Capture。'
Write-Host '不再使用的套件，請在 Claude 桌面版的擴充套件設定中移除（名稱都以 CaptureMate 開頭）。'
