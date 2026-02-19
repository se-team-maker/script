# board_heartbeat.ps1
# Windows 電子黒板の状態を GAS へ送信するスクリプト
#
# 使い方:
#   1. $GAS_URL を実際の GAS Web アプリ URL に置き換える
#   2. 既定の教室名は $ROOM_NAME に書く（引数で上書き可能）
#   3. タスクスケジューラで 30 分ごとに実行するよう設定
#
# タスクスケジューラ設定例:
#   - トリガー: 「ログオン時」「ロック解除時」「30分ごとに繰り返し」
#   - 操作: powershell.exe -ExecutionPolicy Bypass -File "C:\path\board_heartbeat.ps1" -RoomName "第2教室"
#   - 条件: 「ユーザーがログオンしているときのみ実行」

# ==============================================================================
# 設定（環境に合わせて変更）
# ==============================================================================
param(
    [string]$RoomName = $null
)

$GAS_URL   = "https://script.google.com/macros/s/AKfycbyQvW9C_n4kpYfOplI-1cpOqvwpa3Ih7ME3Y4Oiked7xHD1Prs0lLrdfCS8XgosLkTEvg/exec"
$ROOM_NAME = if ([string]::IsNullOrWhiteSpace($RoomName)) { "第1教室" } else { $RoomName }
$SOURCE    = "board_win"

# 期待するプロセス（授業で使うアプリ）
$EXPECTED_PROCESSES = @("chrome", "msedge", "OpenBoard", "POWERPNT")

# 状態保存ディレクトリ（Windows Update の重複送信防止用）
$STATE_DIR = "$env:ProgramData\MeetClassAssistant"

# ==============================================================================
# ヘルパー関数
# ==============================================================================
function New-EventId {
    [guid]::NewGuid().ToString()
}

# GAS へ送信（共通関数）
function Send-ToGAS {
    param(
        [Parameter(Mandatory=$true)]
        [hashtable]$Payload
    )
    $json = $Payload | ConvertTo-Json -Compress
    $maxRetries = 5
    for ($i = 0; $i -lt $maxRetries; $i++) {
        try {
            $response = Invoke-RestMethod -Method Post -Uri $GAS_URL -ContentType "application/json; charset=utf-8" -Body $json -ErrorAction Stop
            if ($response.ok -eq $true) {
                Write-Host "送信成功: event=$($Payload.event) sheet=$($response.sheet)"
                return $true
            } else {
                Write-Warning "GAS エラー: $($response.error)"
            }
        } catch {
            Write-Warning "送信失敗 (試行 $($i + 1)/$maxRetries): $_"
            if ($i -lt $maxRetries - 1) {
                $sleepSec = [math]::Pow(2, $i)
                Start-Sleep -Seconds $sleepSec
            }
        }
    }
    return $false
}

# 状態保存ディレクトリの確保
function Ensure-StateDir {
    if (-not (Test-Path $STATE_DIR)) {
        New-Item -ItemType Directory -Path $STATE_DIR -Force | Out-Null
    }
}

# Windows Update 履歴から直近 1 件を取得
function Get-LatestWindowsUpdate {
    try {
        $session = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        $historyCount = $searcher.GetTotalHistoryCount()
        if ($historyCount -eq 0) {
            return $null
        }
        # 直近 1 件だけ取得
        $history = $searcher.QueryHistory(0, 1)
        if ($history.Count -eq 0) {
            return $null
        }
        $latest = $history[0]
        return @{
            title       = $latest.Title
            date        = $latest.Date.ToString("yyyy-MM-ddTHH:mm:ss")
            result_code = $latest.ResultCode  # 0=NotStarted, 1=InProgress, 2=Succeeded, 3=SucceededWithErrors, 4=Failed, 5=Aborted
            update_id   = $latest.UpdateIdentity.UpdateID
        }
    } catch {
        Write-Warning "Windows Update 履歴の取得に失敗: $_"
        return $null
    }
}

# マイク（オーディオ入力）候補を取得（best-effort）
function Get-AudioInputDevices {
    $list = @()

    try {
        if (Get-Command Get-PnpDevice -ErrorAction SilentlyContinue) {
            $pnp = Get-PnpDevice -Class AudioEndpoint -ErrorAction SilentlyContinue
            foreach ($d in $pnp) {
                $name = $d.FriendlyName
                if ([string]::IsNullOrWhiteSpace($name)) { $name = $d.Name }
                $isMic = $false
                if ($name) { $isMic = $name -match '(?i)microphone|mic|マイク' }
                $list += [ordered]@{
                    name          = $name
                    status        = $d.Status
                    source        = "pnp"
                    mic_candidate = $isMic
                }
            }
        }
    } catch {}

    if (-not $list.Count) {
        try {
            $cim = Get-CimInstance Win32_SoundDevice -ErrorAction SilentlyContinue
            foreach ($d in $cim) {
                $name = $d.Name
                $isMic = $false
                if ($name) { $isMic = $name -match '(?i)microphone|mic|マイク' }
                $list += [ordered]@{
                    name          = $name
                    status        = $d.Status
                    source        = "cim"
                    mic_candidate = $isMic
                }
            }
        } catch {}
    }

    return $list
}

# 前回送った Update ID を取得
function Get-LastSentUpdateId {
    $file = Join-Path $STATE_DIR "last_update_id.txt"
    if (Test-Path $file) {
        return (Get-Content $file -Raw).Trim()
    }
    return $null
}

# 今回送った Update ID を保存
function Save-LastSentUpdateId {
    param([string]$UpdateId)
    Ensure-StateDir
    $file = Join-Path $STATE_DIR "last_update_id.txt"
    $UpdateId | Out-File -FilePath $file -Encoding UTF8 -NoNewline
}

# idle 秒取得（GetLastInputInfo）
Add-Type -ErrorAction SilentlyContinue @"
using System;
using System.Runtime.InteropServices;
public class IdleTime {
    [StructLayout(LayoutKind.Sequential)]
    struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
    public static uint GetIdleTime() {
        LASTINPUTINFO lii = new LASTINPUTINFO();
        lii.cbSize = (uint)System.Runtime.InteropServices.Marshal.SizeOf(lii);
        GetLastInputInfo(ref lii);
        return ((uint)Environment.TickCount - lii.dwTime) / 1000;
    }
}
"@

# ==============================================================================
# 状態収集
# ==============================================================================

# デバイス ID（PC 名）
$deviceId = $env:COMPUTERNAME

# ログインユーザー
$userName = $null
try {
    $userName = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).UserName
} catch {
    $userName = $env:USERNAME
}

# 起動時刻・稼働時間
$uptimeSec = $null
try {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $boot = [Management.ManagementDateTimeConverter]::ToDateTime($os.LastBootUpTime)
    $uptimeSec = [int]((Get-Date) - $boot).TotalSeconds
} catch {}

# ロック判定（LogonUI が存在すればロック中と推定）
$locked = $false
if (Get-Process -Name "LogonUI" -ErrorAction SilentlyContinue) {
    $locked = $true
}

# アイドル時間
$idleSec = $null
try {
    $idleSec = [int][IdleTime]::GetIdleTime()
} catch {}

# ネット疎通（meet.google.com への ping）
$pingMs = $null
try {
    $pingResult = Test-Connection -ComputerName "meet.google.com" -Count 1 -ErrorAction Stop
    if ($pingResult) {
        # PowerShell 5.x と 7.x で ResponseTime / Latency の違いを吸収
        if ($pingResult.ResponseTime) {
            $pingMs = $pingResult.ResponseTime
        } elseif ($pingResult.Latency) {
            $pingMs = $pingResult.Latency
        }
    }
} catch {}

# ディスク空き（C ドライブ）
$diskFreeGb = $null
try {
    $c = Get-PSDrive -Name C -ErrorAction Stop
    $diskFreeGb = [math]::Round($c.Free / 1GB, 1)
} catch {}

# 期待プロセスの生存確認
$proc = @{}
foreach ($name in $EXPECTED_PROCESSES) {
    $proc[$name] = [bool](Get-Process -Name $name -ErrorAction SilentlyContinue)
}

# マイク（オーディオ入力）候補
$audioInputs = Get-AudioInputDevices
$micDevices = @($audioInputs | Where-Object { $_.mic_candidate } | ForEach-Object { $_.name })

# ==============================================================================
# ペイロード組み立て
# ==============================================================================
$detailObj = @{
    locked       = $locked
    idle_sec     = $idleSec
    uptime_sec   = $uptimeSec
    ping_ms      = $pingMs
    disk_free_gb = $diskFreeGb
    process      = $proc
    mic_devices  = $micDevices
    audio_inputs = $audioInputs
}

$payload = @{
    event_id  = (New-EventId)
    event_ts  = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    event     = "BOARD_HEARTBEAT"
    source    = $SOURCE
    device_id = $deviceId
    room      = $ROOM_NAME
    user      = $userName
    detail    = ($detailObj | ConvertTo-Json -Compress)
}

# ==============================================================================
# BOARD_HEARTBEAT を送信
# ==============================================================================
Send-ToGAS -Payload $payload | Out-Null

# ==============================================================================
# Windows Update のログ（直近 1 件、重複送信防止）
# ==============================================================================
$latestUpdate = Get-LatestWindowsUpdate
if ($latestUpdate -ne $null) {
    $lastSentId = Get-LastSentUpdateId
    if ($latestUpdate.update_id -ne $lastSentId) {
        # 新しい更新があれば送信
        $updatePayload = @{
            event_id  = (New-EventId)
            event_ts  = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            event     = "BOARD_WINDOWS_UPDATE"
            source    = $SOURCE
            device_id = $deviceId
            room      = $ROOM_NAME
            user      = $userName
            detail    = ($latestUpdate | ConvertTo-Json -Compress)
        }
        $sent = Send-ToGAS -Payload $updatePayload
        if ($sent) {
            Save-LastSentUpdateId -UpdateId $latestUpdate.update_id
        }
    } else {
        Write-Host "Windows Update: 前回と同じ更新のためスキップ"
    }
}
