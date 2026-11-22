<#
.SYNOPSIS
    Monitors VM idleness, sends ntfy alerts every 15 minutes (Shut Down / Continue), and auto-shuts down after 1 hour of no action.
.DESCRIPTION
    Evaluates VM idleness using mouse/keyboard input (Win32 GetLastInputInfo), rolling CPU average, and rolling network throughput:
    - Sends a mobile push notification via ntfy every 15 minutes while idle (at 15m, 30m, 45m) with inline [Shut Down] and [Continue] actions.
    - Tapping [Shut Down] immediately triggers the Azure Logic App to deallocate the VM and stop billing.
    - Tapping [Continue] cancels auto-shutdown and resets the 1-hour idle countdown (next alert in 15m if still idle).
    - Returning to the VM (mouse/keyboard input or CPU/network activity above thresholds) cancels auto-shutdown and resets the countdown.
    - If 60 minutes pass with no user action, automatically invokes the Azure Logic App to deallocate the VM.
#>
param(
    [string]$StateDir = "C:\ProgramData\AzureIdleMonitor",
    [string]$ConfigPath = "C:\ProgramData\AzureIdleMonitor\config.json",
    [switch]$SendTestNotification
)

$ErrorActionPreference = "Stop"

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

if (-not (Test-Path $StateDir)) {
    New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
}

if (-not (Test-Path $ConfigPath)) {
    throw "Configuration file not found at '$ConfigPath'. Run scripts\Deploy-AzureIdleGuardian.ps1 first."
}

$cfg = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json

$VmName                      = if ($cfg.vmName) { [string]$cfg.vmName } else { $env:COMPUTERNAME }
$ResourceGroup               = if ($cfg.resourceGroup) { [string]$cfg.resourceGroup } else { "" }
$SubscriptionId              = if ($cfg.subscriptionId) { [string]$cfg.subscriptionId } else { "" }
$NotificationIntervalMinutes = if ($cfg.notificationIntervalMinutes) { [int]$cfg.notificationIntervalMinutes } else { 15 }
$AutoShutdownTimeoutMinutes  = if ($cfg.autoShutdownTimeoutMinutes) { [int]$cfg.autoShutdownTimeoutMinutes } elseif ($cfg.idleThresholdMinutes) { [int]$cfg.idleThresholdMinutes } else { 60 }
$MaxAvgCpuPercent            = if ($null -ne $cfg.maxAvgCpuPercent) { [double]$cfg.maxAvgCpuPercent } else { 5.0 }
$MaxAvgNetKbps               = if ($null -ne $cfg.maxAvgNetKbps) { [double]$cfg.maxAvgNetKbps } else { 100.0 }
$NtfyServerUrl               = if ($cfg.ntfyServerUrl) { ([string]$cfg.ntfyServerUrl).TrimEnd('/') } else { "https://ntfy.sh" }
$NtfyTopic                   = [string]$cfg.ntfyTopic
$ShutdownCallbackUrl         = [string]$cfg.shutdownCallbackUrl

if ($NotificationIntervalMinutes -lt 1) {
    $NotificationIntervalMinutes = 15
}
if ($AutoShutdownTimeoutMinutes -lt $NotificationIntervalMinutes) {
    $AutoShutdownTimeoutMinutes = $NotificationIntervalMinutes
}

$callbackSep     = if ($ShutdownCallbackUrl -match '\?') { '&' } else { '?' }
$ApproveUrl      = "${ShutdownCallbackUrl}${callbackSep}decision=approve"
$AutoShutdownUrl = "${ShutdownCallbackUrl}${callbackSep}decision=approve&reason=timeout"
$ContinueUrl     = "${ShutdownCallbackUrl}${callbackSep}decision=continue"
$RestartUrl      = "${ShutdownCallbackUrl}${callbackSep}decision=restart"
$NtfySequenceId  = "$VmName-idle-alert"
$DotSep          = [string][char]0x00B7

$HistoryFile   = Join-Path $StateDir "metrics_history.json"
$LastInputFile = Join-Path $StateDir "last_input.json"
$StateFile     = Join-Path $StateDir "monitor_state.json"
$LogFile       = Join-Path $StateDir "monitor.log"
$UnixEpochUtc  = New-Object DateTime(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)

function Write-MonitorLog([string]$Message) {
    $line = "[{0}] {1}" -f ([DateTime]::UtcNow.ToString("yyyy-MM-dd HH:mm:ss 'UTC'")), $Message
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}

function ConvertFrom-IsoUtc([object]$Value) {
    if ($null -eq $Value) { return $null }
    if ($Value -is [DateTime]) {
        return ([DateTime]$Value).ToUniversalTime()
    }
    if ($Value -is [DateTimeOffset]) {
        return ([DateTimeOffset]$Value).UtcDateTime
    }
    $str = [string]$Value
    if ([string]::IsNullOrWhiteSpace($str)) { return $null }
    try {
        return [DateTimeOffset]::Parse(
            $str,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::RoundtripKind
        ).UtcDateTime
    } catch {
        return $null
    }
}

function ConvertTo-IsoUtc([object]$DateTimeValue) {
    if ($null -eq $DateTimeValue) { return $null }
    return ([DateTime]$DateTimeValue).ToUniversalTime().ToString("o")
}

function ConvertTo-UnixSeconds([DateTime]$UtcTime) {
    return [long][Math]::Floor(($UtcTime.ToUniversalTime() - $UnixEpochUtc).TotalSeconds)
}

function Get-ObjectProperty($Obj, [string]$Name) {
    if ($null -eq $Obj) { return $null }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -ne $prop) { return $prop.Value }
    return $null
}

function Send-NtfyIdleAlert {
    param(
        [string]$Title,
        [string]$MessageBody,
        [int]$Priority = 3,
        [string[]]$Tags = @("hourglass_flowing_sand"),
        [string]$SequenceId = $NtfySequenceId
    )
    $actions = @(
        @{
            action = "http"
            label  = "Keep"
            method = "GET"
            url    = $ContinueUrl
            clear  = $true
        },
        @{
            action = "http"
            label  = "Stop"
            method = "GET"
            url    = $ApproveUrl
            clear  = $true
        },
        @{
            action = "http"
            label  = "Restart"
            method = "GET"
            url    = $RestartUrl
            clear  = $true
        }
    )

    $ntfyPayload = [ordered]@{
        topic       = $NtfyTopic
        title       = $Title
        message     = $MessageBody
        priority    = $Priority
        tags        = $Tags
        sequence_id = $SequenceId
        actions     = $actions
    }
    $jsonBytes = [System.Text.Encoding]::UTF8.GetBytes(($ntfyPayload | ConvertTo-Json -Depth 5))
    return Invoke-RestMethod -Method POST -Uri $NtfyServerUrl -ContentType "application/json; charset=utf-8" -Body $jsonBytes -TimeoutSec 20
}

function Get-LatestNtfyContinueAction {
    param(
        [DateTime]$SinceUtc,
        [string]$LastProcessedEventId
    )
    $sinceEpoch = [Math]::Max(0, (ConvertTo-UnixSeconds $SinceUtc.AddMinutes(-2)))
    $encodedTopic = [Uri]::EscapeDataString($NtfyTopic)
    $pollUrl = "$NtfyServerUrl/$encodedTopic/json?poll=1&since=$sinceEpoch"

    $rawContent = $null
    $lastError = $null
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            $resp = Invoke-WebRequest -UseBasicParsing -Method GET -Uri $pollUrl -TimeoutSec 15
            if ($resp.Content -is [byte[]]) {
                $rawContent = [System.Text.Encoding]::UTF8.GetString($resp.Content)
            } else {
                $rawContent = [string]$resp.Content
            }
            $lastError = $null
            break
        } catch {
            $lastError = $_.Exception.Message
            if ($attempt -lt 2) {
                Start-Sleep -Seconds 2
            }
        }
    }

    if ($null -ne $lastError) {
        return @{
            pollSucceeded = $false
            error         = $lastError
            action        = $null
        }
    }

    $latestMatch = $null
    if (-not [string]::IsNullOrWhiteSpace($rawContent)) {
        $lines = $rawContent -split "`r?`n"
        foreach ($line in $lines) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try {
                $entry = $line | ConvertFrom-Json
            } catch {
                continue
            }

            if ((Get-ObjectProperty $entry "event") -ne "message") { continue }

            $entryId = [string](Get-ObjectProperty $entry "id")
            if (-not [string]::IsNullOrWhiteSpace($LastProcessedEventId) -and $entryId -eq $LastProcessedEventId) {
                continue
            }

            $entryTimeRaw = Get-ObjectProperty $entry "time"
            if ($null -eq $entryTimeRaw) { continue }
            $entryTimeUtc = $UnixEpochUtc.AddSeconds([double]$entryTimeRaw)
            if ($entryTimeUtc -le $SinceUtc) { continue }

            $entryTitle = [string](Get-ObjectProperty $entry "title")
            $entryMsg   = [string](Get-ObjectProperty $entry "message")
            $entryTags  = @()
            $rawTags    = Get-ObjectProperty $entry "tags"
            if ($null -ne $rawTags) { $entryTags = @($rawTags) }

            # Match new Logic App ("Kept on" / "continuing" / arrow_forward) and legacy ("Shutdown skipped" / clock1)
            $isContinueTag   = ($entryTags -contains "arrow_forward") -or ($entryTags -contains "clock1")
            $isContinueTitle = ($entryTitle -match "(?i)\b(kept on|continuing|shutdown skipped)\b")
            $matchesVm       = ($entryTitle -like "*$VmName*") -or ($entryMsg -like "*$VmName*")

            if ($matchesVm -and ($isContinueTag -or $isContinueTitle)) {
                if ($null -eq $latestMatch -or $entryTimeUtc -gt $latestMatch.timeUtc) {
                    $latestMatch = @{
                        id      = $entryId
                        timeUtc = $entryTimeUtc
                        title   = $entryTitle
                    }
                }
            }
        }
    }

    return @{
        pollSucceeded = $true
        error         = $null
        action        = $latestMatch
    }
}

$nowUtc = [DateTime]::UtcNow

# Refresh Win32 GetLastInputInfo only if running interactively and Update-UserInput.ps1 is one-shot (not a daemon loop)
$UpdateInputScript = Join-Path $StateDir "Update-UserInput.ps1"
if ([Environment]::UserInteractive -and $env:USERNAME -ne "SYSTEM" -and (Test-Path $UpdateInputScript)) {
    try {
        $inputScriptText = Get-Content -Path $UpdateInputScript -Raw
        if ($inputScriptText -notmatch '(?i)\bwhile\s*\(') {
            & $UpdateInputScript -StateDir $StateDir
        }
    } catch {}
}

# 1. Sample CPU (%) and Network (KB/s)
try {
    $cpuSample = (Get-Counter '\Processor(_Total)\% Processor Time' -SampleInterval 2 -MaxSamples 1).CounterSamples[0].CookedValue
    $cpuPercent = [math]::Round([double]$cpuSample, 1)
} catch {
    $cpuPercent = 0.0
}

try {
    $netSamples = (Get-Counter '\Network Interface(*)\Bytes Total/sec' -SampleInterval 2 -MaxSamples 1).CounterSamples
    $totalBytesPerSec = ($netSamples | Measure-Object -Property CookedValue -Sum).Sum
    $netKbps = [math]::Round(($totalBytesPerSec / 1024.0), 1)
} catch {
    $netKbps = 0.0
}

# 2. Evaluate OS boot time and user input idle duration
$os = Get-CimInstance Win32_OperatingSystem
$bootTimeUtc = $os.LastBootUpTime.ToUniversalTime()
$uptimeMinutes = [math]::Max(0.0, [math]::Round(($nowUtc - $bootTimeUtc).TotalMinutes, 1))

$lastInputUtc = $bootTimeUtc
if (Test-Path $LastInputFile) {
    try {
        $inputData = Get-Content -Path $LastInputFile -Raw | ConvertFrom-Json
        $parsedInputUtc = ConvertFrom-IsoUtc (Get-ObjectProperty $inputData "lastInputAtUtc")
        if ($null -ne $parsedInputUtc -and $parsedInputUtc -gt $bootTimeUtc) {
            $lastInputUtc = $parsedInputUtc
        }
    } catch {}
}
$inputIdleMinutes = [math]::Max(0.0, [math]::Round(($nowUtc - $lastInputUtc).TotalMinutes, 1))

# 3. Update rolling metrics window (sized to notificationIntervalMinutes)
$history = @()
if (Test-Path $HistoryFile) {
    try {
        $raw = Get-Content -Path $HistoryFile -Raw | ConvertFrom-Json
        if ($raw) { $history = @($raw) }
    } catch {
        $history = @()
    }
}

$cutoffUtc = $nowUtc.AddMinutes(-1 * ($NotificationIntervalMinutes + 1))
$history = @(
    $history | Where-Object {
        $ts = ConvertFrom-IsoUtc (Get-ObjectProperty $_ "timestampUtc")
        ($null -ne $ts) -and ($ts -ge $cutoffUtc) -and ($ts -ge $bootTimeUtc)
    }
)
$history += [PSCustomObject]@{
    timestampUtc = $nowUtc.ToString("o")
    cpuPercent   = $cpuPercent
    netKbps      = $netKbps
}
ConvertTo-Json -InputObject @($history) -Depth 4 | Set-Content -Path $HistoryFile -Encoding UTF8 -Force

$avgCpu = [math]::Round((($history | Measure-Object -Property cpuPercent -Average).Average), 1)
$avgNet = [math]::Round((($history | Measure-Object -Property netKbps -Average).Average), 1)

# 4. Dispatch test notification if requested
if ($SendTestNotification) {
    $idleFloor = [int][math]::Floor($inputIdleMinutes)
    $previewRem = [int][math]::Max(1, $AutoShutdownTimeoutMinutes - $NotificationIntervalMinutes)
    $previewShutdownTime = $nowUtc.AddMinutes($previewRem).ToLocalTime().ToString("h:mm tt")
    $totalAlerts = [int][Math]::Max(1, [Math]::Floor(($AutoShutdownTimeoutMinutes - 1) / $NotificationIntervalMinutes))
    $title = "Test: ${previewRem}m left $DotSep $VmName"
    $msg   = "Idle ${idleFloor}m $DotSep stops $previewShutdownTime $DotSep 1/$totalAlerts"
    $resp  = Send-NtfyIdleAlert -Title $title -MessageBody $msg -Priority 3 -Tags @("hourglass_flowing_sand") -SequenceId "$VmName-idle-test"
    Write-MonitorLog "Sent TEST push notification to ntfy topic '$NtfyTopic' (id: $($resp.id))"
    Write-Output $resp
    exit 0
}

# 5. Load or initialize persisted idle cycle state
$state = $null
if (Test-Path $StateFile) {
    try {
        $state = Get-Content -Path $StateFile -Raw | ConvertFrom-Json
    } catch {
        $state = $null
    }
}

$savedBootUtc       = ConvertFrom-IsoUtc (Get-ObjectProperty $state "bootTimeUtc")
$savedCycleStartUtc = ConvertFrom-IsoUtc (Get-ObjectProperty $state "cycleStartUtc")
$isFreshOrRebooted  = ($null -eq $savedBootUtc) -or ($null -eq $savedCycleStartUtc) -or ([Math]::Abs(($savedBootUtc - $bootTimeUtc).TotalMinutes) -gt 2)

if ($isFreshOrRebooted) {
    # On fresh boot, anchor to boot time; on mid-session install/upgrade, anchor to now to avoid immediate shutdown without alerts
    $cycleStartUtc          = if ($uptimeMinutes -le $NotificationIntervalMinutes) { $bootTimeUtc } else { $nowUtc }
    $lastBusyAtUtc          = $null
    $lastContinueAtUtc      = $null
    $lastContinueEventId    = $null
    $firstNotifiedAtUtc     = $null
    $lastNotifiedAtUtc      = $null
    $notificationCount      = 0
    $shutdownTriggeredAtUtc = $null
    $ntfyMessageId          = $null
} else {
    $cycleStartUtc          = $savedCycleStartUtc
    $lastBusyAtUtc          = ConvertFrom-IsoUtc (Get-ObjectProperty $state "lastBusyAtUtc")
    $lastContinueAtUtc      = ConvertFrom-IsoUtc (Get-ObjectProperty $state "lastContinueAtUtc")
    $lastContinueEventId    = [string](Get-ObjectProperty $state "lastContinueEventId")
    $firstNotifiedAtUtc     = ConvertFrom-IsoUtc (Get-ObjectProperty $state "firstNotifiedAtUtc")
    $lastNotifiedAtUtc      = ConvertFrom-IsoUtc (Get-ObjectProperty $state "lastNotifiedAtUtc")
    $notificationCount      = [int](Get-ObjectProperty $state "notificationCount")
    $shutdownTriggeredAtUtc = ConvertFrom-IsoUtc (Get-ObjectProperty $state "shutdownTriggeredAtUtc")
    $ntfyMessageId          = [string](Get-ObjectProperty $state "ntfyMessageId")
}

# 6. Check rolling resource thresholds and history readiness
$toleranceMinutes = [Math]::Min(0.5, $NotificationIntervalMinutes * 0.1)
$oldestSampleUtc = ConvertFrom-IsoUtc (Get-ObjectProperty $history[0] "timestampUtc")
$oldestSampleMinutes = if ($null -ne $oldestSampleUtc) {
    [math]::Max(0.0, [math]::Round(($nowUtc - $oldestSampleUtc).TotalMinutes, 1))
} else {
    0.0
}

$isHistoryReady = ($uptimeMinutes -ge ($NotificationIntervalMinutes - $toleranceMinutes)) -and ($oldestSampleMinutes -ge [Math]::Max(0, $NotificationIntervalMinutes - 6))
$isCpuIdle      = ($avgCpu -le $MaxAvgCpuPercent)
$isNetIdle      = ($avgNet -le $MaxAvgNetKbps)

if (-not $isCpuIdle -or -not $isNetIdle) {
    $lastBusyAtUtc = $nowUtc
}

# 7. Poll ntfy for a user 'Continue' action before evaluating alerts or auto-shutdown
$ntfyPollFailed = $false
if ($notificationCount -gt 0) {
    $pollResult = Get-LatestNtfyContinueAction -SinceUtc $cycleStartUtc -LastProcessedEventId $lastContinueEventId
    if (-not $pollResult.pollSucceeded) {
        $ntfyPollFailed = $true
        Write-MonitorLog "WARNING: Failed to poll ntfy for Continue action: $($pollResult.error)"
    } elseif ($null -ne $pollResult.action) {
        $act = $pollResult.action
        # Clamp to nowUtc in case of minor clock skew on the ntfy server
        $clampedContinueUtc = if ($act.timeUtc -gt $nowUtc) { $nowUtc } else { $act.timeUtc }
        $lastContinueAtUtc   = $clampedContinueUtc
        $lastContinueEventId = $act.id
        Write-MonitorLog "User tapped Continue (ntfy id: $($act.id), at: $($act.timeUtc.ToString('o'))). Auto-shutdown cancelled and countdown reset."
    }
}

# 8. Advance idle cycle start whenever input, CPU/network activity, or Continue occurs
$newCycleStartUtc = $cycleStartUtc
$resetReason = $null

if ($bootTimeUtc -gt $newCycleStartUtc) {
    $newCycleStartUtc = $bootTimeUtc
    $resetReason = "boot"
}
if ($lastInputUtc -gt $newCycleStartUtc) {
    $newCycleStartUtc = $lastInputUtc
    $resetReason = "user input"
}
if ($null -ne $lastBusyAtUtc -and $lastBusyAtUtc -gt $newCycleStartUtc) {
    $newCycleStartUtc = $lastBusyAtUtc
    $resetReason = "CPU/network activity"
}
if ($null -ne $lastContinueAtUtc -and $lastContinueAtUtc -gt $newCycleStartUtc) {
    $newCycleStartUtc = $lastContinueAtUtc
    $resetReason = "Continue button"
}

if (($newCycleStartUtc - $cycleStartUtc).TotalSeconds -ge 1) {
    if ($notificationCount -gt 0 -or $null -ne $shutdownTriggeredAtUtc) {
        Write-MonitorLog "Idle countdown reset due to $resetReason (was ${notificationCount} alert(s) into cycle)."
    }
    $cycleStartUtc          = $newCycleStartUtc
    $firstNotifiedAtUtc     = $null
    $lastNotifiedAtUtc      = $null
    $notificationCount      = 0
    $shutdownTriggeredAtUtc = $null
    $ntfyMessageId          = $null
}

# 9. Compute cycle elapsed time and auto-shutdown deadline
$cycleElapsedMinutes = [math]::Max(0.0, [math]::Round(($nowUtc - $cycleStartUtc).TotalMinutes, 1))
$deadlineUtc = $cycleStartUtc.AddMinutes($AutoShutdownTimeoutMinutes)
if ($null -ne $firstNotifiedAtUtc) {
    $postFirstAlertGraceMinutes = [Math]::Max(0, $AutoShutdownTimeoutMinutes - $NotificationIntervalMinutes)
    $graceDeadlineUtc = $firstNotifiedAtUtc.AddMinutes($postFirstAlertGraceMinutes)
    if ($graceDeadlineUtc -gt $deadlineUtc) {
        $deadlineUtc = $graceDeadlineUtc
    }
}
$remainingMinutes = [math]::Max(0.0, ($deadlineUtc - $nowUtc).TotalMinutes)

Write-MonitorLog "Check: CycleIdle=${cycleElapsedMinutes}m/${AutoShutdownTimeoutMinutes}m, InputIdle=${inputIdleMinutes}m, Uptime=${uptimeMinutes}m, HistorySpan=${oldestSampleMinutes}m, AvgCPU=${avgCpu}% (Max=${MaxAvgCpuPercent}%), AvgNet=${avgNet}KB/s (Max=${MaxAvgNetKbps}KB/s), AlertsSent=${notificationCount}"

# 10. Trigger auto-shutdown after 1 hour of no action, or send 15-minute reminder alerts
if ($isHistoryReady -and $isCpuIdle -and $isNetIdle) {
    if ($notificationCount -ge 1 -and $remainingMinutes -le $toleranceMinutes) {
        if ($ntfyPollFailed -and $nowUtc -lt $deadlineUtc.AddMinutes(10)) {
            Write-MonitorLog "Auto-shutdown deadline reached, but deferring 1 cycle because ntfy poll for Continue failed."
        } elseif ($null -ne $shutdownTriggeredAtUtc -and ($nowUtc - $shutdownTriggeredAtUtc).TotalMinutes -lt 15) {
            Write-MonitorLog "Auto-shutdown already requested at $($shutdownTriggeredAtUtc.ToString('o')); awaiting Azure VM deallocation."
        } else {
            try {
                $shutdownResp = Invoke-RestMethod -Method GET -Uri $AutoShutdownUrl -TimeoutSec 30
                $shutdownTriggeredAtUtc = $nowUtc
                Write-MonitorLog "AUTO-SHUTDOWN TRIGGERED! No action after ${cycleElapsedMinutes}m idle (${notificationCount} alerts sent). Logic App response: $($shutdownResp | ConvertTo-Json -Compress)"
            } catch {
                Write-MonitorLog "ERROR: Auto-shutdown Logic App request failed: $($_.Exception.Message)"
            }
        }
    } else {
        $shouldNotify = $false
        if ($notificationCount -eq 0) {
            $shouldNotify = ($cycleElapsedMinutes -ge ($NotificationIntervalMinutes - $toleranceMinutes))
        } elseif ($null -ne $lastNotifiedAtUtc) {
            $minutesSinceLastNotify = ($nowUtc - $lastNotifiedAtUtc).TotalMinutes
            $shouldNotify = ($minutesSinceLastNotify -ge ($NotificationIntervalMinutes - $toleranceMinutes))
        }

        if ($shouldNotify) {
            $effectiveRemainingMinutes = $remainingMinutes
            if ($notificationCount -eq 0) {
                $minGrace = [Math]::Max(0, $AutoShutdownTimeoutMinutes - $NotificationIntervalMinutes)
                if ($effectiveRemainingMinutes -lt $minGrace) {
                    $effectiveRemainingMinutes = $minGrace
                }
            }

            $idleFloor       = [int][math]::Floor($cycleElapsedMinutes)
            $remDisplay      = [int][math]::Max(1, [math]::Round($effectiveRemainingMinutes))
            $shutdownTimeStr = $nowUtc.AddMinutes($remDisplay).ToLocalTime().ToString("h:mm tt")
            $totalAlerts     = [int][Math]::Max(1, [Math]::Floor(($AutoShutdownTimeoutMinutes - 1) / $NotificationIntervalMinutes))
            $alertNumber     = $notificationCount + 1
            $isFinalWarning  = ($remDisplay -le $NotificationIntervalMinutes) -or ($alertNumber -ge $totalAlerts)

            if ($isFinalWarning) {
                $priority = 5
                $tags     = @("rotating_light")
                $title    = "${remDisplay}m left! $DotSep $VmName"
                $msg      = "Idle ${idleFloor}m $DotSep stops $shutdownTimeStr $DotSep ${alertNumber}/${totalAlerts}"
            } elseif ($alertNumber -ge 2) {
                $priority = 4
                $tags     = @("alarm_clock")
                $title    = "${remDisplay}m left $DotSep $VmName"
                $msg      = "Idle ${idleFloor}m $DotSep stops $shutdownTimeStr $DotSep ${alertNumber}/${totalAlerts}"
            } else {
                $priority = 3
                $tags     = @("hourglass_flowing_sand")
                $title    = "${remDisplay}m left $DotSep $VmName"
                $msg      = "Idle ${idleFloor}m $DotSep stops $shutdownTimeStr $DotSep ${alertNumber}/${totalAlerts}"
            }

            try {
                $resp = Send-NtfyIdleAlert -Title $title -MessageBody $msg -Priority $priority -Tags $tags -SequenceId $NtfySequenceId
                if ($null -eq $firstNotifiedAtUtc) {
                    $firstNotifiedAtUtc = $nowUtc
                }
                $lastNotifiedAtUtc = $nowUtc
                $notificationCount++
                $ntfyMessageId = [string]$resp.id
                Write-MonitorLog "IDLE ALERT #${notificationCount} SENT! Idle=${idleFloor}m, AutoShutdownIn=${remDisplay}m, ntfy id=$($resp.id)."
            } catch {
                Write-MonitorLog "ERROR: Failed to send ntfy idle alert: $($_.Exception.Message)"
            }
        }
    }
}

# 11. Persist monitor state
$newState = [ordered]@{
    bootTimeUtc            = ConvertTo-IsoUtc $bootTimeUtc
    cycleStartUtc          = ConvertTo-IsoUtc $cycleStartUtc
    lastBusyAtUtc          = ConvertTo-IsoUtc $lastBusyAtUtc
    lastContinueAtUtc      = ConvertTo-IsoUtc $lastContinueAtUtc
    lastContinueEventId    = $lastContinueEventId
    firstNotifiedAtUtc     = ConvertTo-IsoUtc $firstNotifiedAtUtc
    lastNotifiedAtUtc      = ConvertTo-IsoUtc $lastNotifiedAtUtc
    notificationCount      = $notificationCount
    shutdownTriggeredAtUtc = ConvertTo-IsoUtc $shutdownTriggeredAtUtc
    idleMinutes            = $cycleElapsedMinutes
    avgCpuPercent          = $avgCpu
    avgNetKbps             = $avgNet
    ntfyMessageId          = $ntfyMessageId
}
$newState | ConvertTo-Json -Depth 4 | Set-Content -Path $StateFile -Encoding UTF8 -Force
