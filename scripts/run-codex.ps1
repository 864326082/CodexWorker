<#
.SYNOPSIS
  Delegate a task to the local Codex CLI (`codex exec` or `codex app-server --stdio` RPC) and print a
  compact report for the supervising agent: status, engine, approval summary, goal state, session
  id, quota, baseline, Codex's final message, and git changes. (Pure local Codex CLI; never launches
  Codex Desktop App.)

  Capabilities:
    - Codex CLI Goal mode (-Goal / -GoalFile / -GoalAction / -GoalTokenBudget / -MaxGoalTurns) via
      Codex CLI's headless stdio JSON-RPC subcommand (`thread/goal/set|get|clear`).
    - Antigravity-side automatic approval review (-ApprovalMode antigravity-auto, default) via
      `scripts/codex-cli-runner.mjs` + `scripts/approval-reviewer.mjs` with audit trail (`approvals.jsonl`).
    - Codex built-in Guardian review (-ApprovalMode codex-auto).
    - User-gated no-review mode (-ApprovalMode none -UserApprovedNoReview), blocked with exit code 16
      unless explicit user confirmation is supplied.
    - Quota pre-check, Git baseline snapshot, watchdog process-tree kill, and auto-resume on
      transient/interrupted failures.

  Exit codes:
    0 ok / goal_paused, 10 quota_exhausted, 11 auth, 12 transient, 13 timeout, 14 interrupted,
    15 needs_approval, 16 approval_required, 17 goal_blocked, 18 goal_budget_limited,
    19 goal_max_turns, 1 failed.
#>
[CmdletBinding()]
param(
    [string]$TaskFile,
    [Parameter(Mandatory)][string]$WorkDir,
    [string]$OutDir,
    [string]$SessionId,
    [ValidateSet('read-only', 'workspace-write', 'danger-full-access')][string]$Sandbox = 'workspace-write',
    [string]$Model,
    [ValidateSet('low', 'medium', 'high', 'xhigh', 'max', 'ultra')][string]$Effort,
    [double]$TimeoutMinutes = 0,
    [int]$MaxRetries = -1,
    [double]$QuotaGuardPercent = 0,
    [ValidateSet('antigravity-auto', 'codex-auto', 'none')][string]$ApprovalMode,
    [switch]$UserApprovedNoReview,
    [ValidateSet('decline', 'pause')][string]$OnUncertain,
    [string[]]$AllowCommandPattern,
    [string[]]$AllowNetworkHost,
    [string[]]$AddDir,
    [string]$Goal,
    [string]$GoalFile,
    [long]$GoalTokenBudget = 0,
    [ValidateSet('set', 'get', 'pause', 'resume', 'clear')][string]$GoalAction,
    [int]$MaxGoalTurns = 0,
    [switch]$Network,
    [switch]$Subagents,
    [switch]$Worktree,
    [switch]$SkipGitCheck,
    [switch]$Force,
    [switch]$NoGuardrails
)

$ErrorActionPreference = 'Stop'
$utf8 = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = $utf8
[Console]::InputEncoding = $utf8
[Console]::OutputEncoding = $utf8

# ---- Settings: script params > <skill>/config.json > built-in defaults / ~/.codex/config.toml ----
$cfg = $null
$skillRoot = Split-Path -Parent $PSScriptRoot
$cfgPath = Join-Path $skillRoot 'config.json'
if (Test-Path -LiteralPath $cfgPath) {
    $cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding utf8 | ConvertFrom-Json
}
if ($TimeoutMinutes -le 0) { $TimeoutMinutes = if ($cfg -and $cfg.timeout_minutes) { [double]$cfg.timeout_minutes } else { 90 } }
if ($MaxRetries -lt 0) { $MaxRetries = if ($cfg -and $null -ne $cfg.max_retries) { [int]$cfg.max_retries } else { 2 } }
if ($QuotaGuardPercent -le 0) { $QuotaGuardPercent = if ($cfg -and $cfg.quota_guard_percent) { [double]$cfg.quota_guard_percent } else { 98 } }
if (-not $ApprovalMode) {
    $ApprovalMode = if ($cfg -and $cfg.approval_mode) { [string]$cfg.approval_mode } else { 'antigravity-auto' }
}

$cfgApproval = if ($cfg -and $cfg.approval) { $cfg.approval } else { $null }
if (-not $OnUncertain) {
    $OnUncertain = if ($cfgApproval -and $cfgApproval.on_uncertain) { [string]$cfgApproval.on_uncertain } else { 'decline' }
}
$allowWriteOutside = if ($cfgApproval -and $null -ne $cfgApproval.allow_write_outside_workdir) { [bool]$cfgApproval.allow_write_outside_workdir } else { $false }
$allowGitPush = if ($cfgApproval -and $null -ne $cfgApproval.allow_git_push) { [bool]$cfgApproval.allow_git_push } else { $false }
$allowNetworkHosts = if ($cfgApproval -and $cfgApproval.allow_network_hosts) { @($cfgApproval.allow_network_hosts) } else { @() }
if ($AllowNetworkHost) { $allowNetworkHosts = @($allowNetworkHosts) + @($AllowNetworkHost) }
$extraAllowPatterns = if ($cfgApproval -and $cfgApproval.extra_allow_patterns) { @($cfgApproval.extra_allow_patterns) } else { @() }
if ($AllowCommandPattern) { $extraAllowPatterns = @($extraAllowPatterns) + @($AllowCommandPattern) }
$extraDenyPatterns = if ($cfgApproval -and $cfgApproval.extra_deny_patterns) { @($cfgApproval.extra_deny_patterns) } else { @() }

$cfgGoal = if ($cfg -and $cfg.goal) { $cfg.goal } else { $null }
if ($GoalTokenBudget -le 0 -and $cfgGoal -and $null -ne $cfgGoal.default_token_budget) {
    $GoalTokenBudget = [long]$cfgGoal.default_token_budget
}
if ($MaxGoalTurns -le 0) {
    $MaxGoalTurns = if ($cfgGoal -and $cfgGoal.max_continuation_turns) { [int]$cfgGoal.max_continuation_turns } else { 8 }
}
$autoTurnGraceMs = if ($cfgGoal -and $null -ne $cfgGoal.auto_turn_grace_ms) { [int]$cfgGoal.auto_turn_grace_ms } else { 3000 }

if ($GoalFile) {
    $resolvedGoalFile = (Resolve-Path -LiteralPath $GoalFile).Path
    $Goal = (Get-Content -LiteralPath $resolvedGoalFile -Raw -Encoding utf8).Trim()
}

$isGoalControlOnly = $GoalAction -in 'get', 'pause', 'clear'
$isGoalMode = [bool]($Goal -or $GoalAction)

$WorkDir = (Resolve-Path -LiteralPath $WorkDir).Path
$resolvedAddDirs = @()
if ($AddDir) {
    foreach ($d in $AddDir) {
        if ($d) { $resolvedAddDirs += (Resolve-Path -LiteralPath $d).Path }
    }
}

$workerHome = Join-Path $HOME '.codex-worker'
if (-not $OutDir) { $OutDir = Join-Path $workerHome 'runs' }
$quotaStateFile = Join-Path $workerHome 'quota-state.json'
New-Item -ItemType Directory -Force -Path $workerHome | Out-Null
$runSuffix = [guid]::NewGuid().ToString('N').Substring(0, 6)
$runDir = Join-Path $OutDir ("run-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + "-p$PID-$runSuffix")
New-Item -ItemType Directory -Force -Path $runDir | Out-Null

# ---- Safety guardrails BEFORE spawning Codex ----
if (-not $isGoalControlOnly -and ($ApprovalMode -eq 'none' -or $Sandbox -eq 'danger-full-access')) {
    if (-not ($ApprovalMode -eq 'none' -and $UserApprovedNoReview.IsPresent)) {
        $blockMsg = 'Unreviewed mode (-ApprovalMode none / -Sandbox danger-full-access) requires explicit user permission first. Ask the user for permission, then re-run with -ApprovalMode none -UserApprovedNoReview.'
        @{
            status = 'approval_required'
            stage  = 'safety_gate'
            reason = $blockMsg
        } | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $runDir 'status.json') -Encoding utf8
        Write-Output '=== codex-worker report ==='
        Write-Output 'status    : approval_required (Codex was NOT started)'
        Write-Output "reason    : $blockMsg"
        Write-Output "run_dir   : $runDir"
        exit 16
    }
}

if ($isGoalControlOnly -and -not $SessionId) {
    Write-Output 'status    : failed'
    Write-Output "ERROR: -SessionId is required when using -GoalAction $GoalAction"
    exit 1
}

if (-not $isGoalControlOnly -and -not $TaskFile -and -not $Goal -and -not ($GoalAction -eq 'resume' -and $SessionId)) {
    Write-Output 'status    : failed'
    Write-Output 'ERROR: Either -TaskFile or -Goal/-GoalFile is required (unless using -GoalAction get|pause|clear).'
    exit 1
}

if ($Worktree -and ($isGoalMode -or $ApprovalMode -eq 'antigravity-auto')) {
    Write-Output 'status    : failed'
    Write-Output 'ERROR: -Worktree is only supported with codex exec mode. For Goal or antigravity-auto mode, create a git worktree first (git worktree add ...) and pass it as -WorkDir.'
    exit 1
}

$codexCmd = Get-Command codex.cmd -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $codexCmd) {
    $codexCmd = Get-Command codex -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
}
if (-not $codexCmd) {
    Write-Output 'status    : failed'
    Write-Output 'ERROR: codex CLI not found. Install with: npm i -g @openai/codex'
    exit 1
}

$useAppServer = $isGoalMode -or ($ApprovalMode -eq 'antigravity-auto')
$nodeCmd = $null
$runnerScript = Join-Path $PSScriptRoot 'codex-cli-runner.mjs'
if ($useAppServer) {
    $nodeCmd = Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $nodeCmd) {
        $nodeCmd = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    if (-not $nodeCmd) {
        Write-Output 'status    : failed'
        Write-Output 'ERROR: node.exe not found; Node.js is required for Goal mode and antigravity-auto approval review.'
        exit 1
    }
    if (-not (Test-Path -LiteralPath $runnerScript)) {
        Write-Output 'status    : failed'
        Write-Output "ERROR: App runner script not found at $runnerScript"
        exit 1
    }
}

$lastMsg = Join-Path $runDir 'last-message.md'
$taskCopy = Join-Path $runDir 'task.md'
$approvalsFile = Join-Path $runDir 'approvals.jsonl'
$pendingApprovalFile = Join-Path $runDir 'pending-approval.json'
$continueFile = Join-Path $runDir 'continue.md'

if (-not $isGoalControlOnly) {
    if ($TaskFile) {
        $TaskFile = (Resolve-Path -LiteralPath $TaskFile).Path
        $taskText = Get-Content -LiteralPath $TaskFile -Raw -Encoding utf8
    } elseif ($Goal) {
        $taskText = $Goal
    } else {
        $taskText = '继续推进当前 Goal：先检查当前工作区进度与未完成事项，完成剩余实现与验证，然后更新 Goal 状态。'
    }

    $guardPath = Join-Path $skillRoot 'resources\guardrails.md'
    $subagentsPath = Join-Path $skillRoot 'resources\subagents.md'
    if (-not $SessionId) {
        if ($Subagents -and (Test-Path -LiteralPath $subagentsPath)) {
            $subText = (Get-Content -LiteralPath $subagentsPath -Raw -Encoding utf8).Trim()
            if ($subText) { $taskText = $taskText.TrimEnd() + "`n`n---`n" + $subText + "`n" }
        }
        if (-not $NoGuardrails -and (Test-Path -LiteralPath $guardPath)) {
            $guardText = (Get-Content -LiteralPath $guardPath -Raw -Encoding utf8).Trim()
            if ($guardText) { $taskText = $taskText.TrimEnd() + "`n`n---`n" + $guardText + "`n" }
        }
    }
    [IO.File]::WriteAllText($taskCopy, $taskText, $utf8)
    [IO.File]::WriteAllText($continueFile, "上一次执行意外中断了。请先用 git status / git diff 检查当前已有的改动，再继续完成原任务，不要重复已完成的部分。最终回复格式与原任务要求一致。", $utf8)
}

# ---------------------------------- helpers ----------------------------------
$sessionsRoot = Join-Path $HOME '.codex\sessions'

function Find-SessionFiles([string]$Filter, [int]$Limit = 20) {
    if (-not (Test-Path -LiteralPath $sessionsRoot)) { return @() }
    $dirs = 0..2 | ForEach-Object { Join-Path $sessionsRoot ((Get-Date).AddDays(-$_).ToString('yyyy\\MM\\dd')) } |
        Where-Object { Test-Path -LiteralPath $_ }
    $files = @(if ($dirs) { Get-ChildItem -LiteralPath $dirs -Filter $Filter -File -ErrorAction SilentlyContinue })
    if (-not $files) { $files = @(Get-ChildItem -LiteralPath $sessionsRoot -Recurse -Filter $Filter -File -ErrorAction SilentlyContinue) }
    $files | Sort-Object LastWriteTime -Descending | Select-Object -First $Limit
}

function Parse-Timestamp($Ts, [datetime]$FallbackLocal) {
    if ($Ts -is [DateTimeOffset]) { return $Ts.ToLocalTime() }
    if ($Ts -is [DateTime]) {
        $kind = if ($Ts.Kind -eq [DateTimeKind]::Unspecified) { [DateTimeKind]::Utc } else { $Ts.Kind }
        return [DateTimeOffset]::new([DateTime]::SpecifyKind($Ts, $kind)).ToLocalTime()
    }
    if ($Ts -is [string] -and $Ts) {
        try {
            return [DateTimeOffset]::Parse($Ts, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal).ToLocalTime()
        } catch {}
    }
    [DateTimeOffset]$FallbackLocal
}

function Get-LatestValidRateLimits([string]$File) {
    if (-not $File -or -not (Test-Path -LiteralPath $File)) { return $null }
    $rlMatches = Select-String -LiteralPath $File -Pattern '"rate_limits":{' -SimpleMatch
    if (-not $rlMatches) { return $null }
    for ($i = $rlMatches.Count - 1; $i -ge 0; $i--) {
        try {
            $obj = $rlMatches[$i].Line | ConvertFrom-Json
            $rl = $obj.payload.rate_limits
            if ($rl -and ($rl.primary -or $rl.secondary -or $rl.rate_limit_reached_type)) {
                return [pscustomobject]@{ RateLimits = $rl; Timestamp = $obj.timestamp }
            }
        } catch {}
    }
    $null
}

function Parse-UnlockUnix([string]$Message, [DateTimeOffset]$RefTime, $RlFallback) {
    if ($Message -match '(?i)try again at\s+(\d{1,2}:\d{2}\s*(?:AM|PM)?)') {
        $norm = ($Matches[1].Trim() -replace '\s+', ' ').ToUpperInvariant()
        if ($norm -match '^(\d{1,2}:\d{2})(AM|PM)$') { $norm = "$($Matches[1]) $($Matches[2])" }
        try {
            $t = [datetime]::ParseExact($norm, [string[]]@('h:mm tt', 'hh:mm tt', 'H:mm', 'HH:mm'), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None)
            $cand = [datetime]::new($RefTime.Year, $RefTime.Month, $RefTime.Day, $t.Hour, $t.Minute, 0)
            $dto = [DateTimeOffset]::new($cand, $RefTime.Offset)
            if ($dto -le $RefTime) { $dto = $dto.AddDays(1) }
            return $dto.AddSeconds(60).ToUnixTimeSeconds()
        } catch {}
    }
    if ($Message -match '(?i)try again in\s+(.+?)(?:\.|$)') {
        $span = $Matches[1]
        $sec = 0
        if ($span -match '(\d+)\s*day') { $sec += [int]$Matches[1] * 86400 }
        if ($span -match '(\d+)\s*hour') { $sec += [int]$Matches[1] * 3600 }
        if ($span -match '(\d+)\s*min') { $sec += [int]$Matches[1] * 60 }
        if ($sec -gt 0) { return $RefTime.ToUnixTimeSeconds() + $sec + 60 }
    }
    if ($RlFallback -and $RlFallback.primary -and $RlFallback.primary.resets_at) {
        $r = [long]$RlFallback.primary.resets_at
        if ($r -gt $RefTime.ToUnixTimeSeconds()) { return $r + 30 }
    }
    $RefTime.ToUnixTimeSeconds() + 300
}

function Get-RecentQuotaSnapshot {
    $files = @(Find-SessionFiles '*.jsonl' 15)
    $bestRl = $null; $bestRlTime = [DateTimeOffset]::MinValue
    $latestErr = $null; $latestOkTime = [DateTimeOffset]::MinValue

    foreach ($f in $files) {
        $rlHit = Get-LatestValidRateLimits $f.FullName
        if ($rlHit) {
            $t = Parse-Timestamp $rlHit.Timestamp $f.LastWriteTime
            if ($t -gt $bestRlTime) { $bestRl = $rlHit.RateLimits; $bestRlTime = $t }
        }
        $errMatch = Select-String -LiteralPath $f.FullName -Pattern 'usage_limit_exceeded' -SimpleMatch | Select-Object -Last 1
        if ($errMatch) {
            try {
                $obj = $errMatch.Line | ConvertFrom-Json
                $t = Parse-Timestamp $obj.timestamp $f.LastWriteTime
                if (-not $latestErr -or $t -gt $latestErr.Time) {
                    $latestErr = [pscustomobject]@{ Time = $t; Message = [string]$obj.payload.error.message }
                }
            } catch {}
        }
        $okMatch = Select-String -LiteralPath $f.FullName -Pattern '"last_agent_message":' -SimpleMatch | Select-Object -Last 1
        if ($okMatch) {
            try {
                $obj = $okMatch.Line | ConvertFrom-Json
                if ($obj.payload.last_agent_message -and -not $obj.payload.error) {
                    $t = Parse-Timestamp $obj.timestamp $f.LastWriteTime
                    if ($t -gt $latestOkTime) { $latestOkTime = $t }
                }
            } catch {}
        }
    }
    [pscustomobject]@{ RateLimits = $bestRl; LatestLimitError = $latestErr; LatestOkTime = $latestOkTime }
}

function Get-QuotaWindows($Rl) {
    if (-not $Rl) { return @() }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    foreach ($k in 'primary', 'secondary') {
        $w = $Rl.$k
        if (-not $w) { continue }
        $expired = $w.resets_at -and $w.resets_at -lt $now
        [pscustomobject]@{
            Label   = switch ($w.window_minutes) { 300 { '5h' } 10080 { 'weekly' } default { "$($w.window_minutes)min" } }
            Used    = if ($expired) { 0 } else { [double]$w.used_percent }
            Expired = $expired
            Reset   = if ($w.resets_at) { [DateTimeOffset]::FromUnixTimeSeconds([long]$w.resets_at).LocalDateTime.ToString('MM-dd HH:mm') } else { '?' }
        }
    }
}

function Format-Quota($Rl) {
    $ws = @(Get-QuotaWindows $Rl)
    if (-not $ws) { return '(unknown)' }
    ($ws | ForEach-Object { '{0} {1}% used (resets {2})' -f $_.Label, $_.Used, $_.Reset }) -join ' | '
}

function Get-QuotaBlockReason($Snap) {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if (Test-Path -LiteralPath $quotaStateFile) {
        try {
            $st = Get-Content -LiteralPath $quotaStateFile -Raw -Encoding utf8 | ConvertFrom-Json
            if ($st.blocked_until_unix -and [long]$st.blocked_until_unix -gt $now -and (-not $Snap.LatestOkTime -or $Snap.LatestOkTime.ToUnixTimeSeconds() -le [long]$st.recorded_unix)) {
                $r = [DateTimeOffset]::FromUnixTimeSeconds([long]$st.blocked_until_unix).LocalDateTime.ToString('MM-dd HH:mm')
                return "cached quota lock until $r ($($st.reason))"
            }
        } catch {}
    }
    if ($Snap.LatestLimitError -and $Snap.LatestLimitError.Time -gt $Snap.LatestOkTime) {
        $unlockUnix = Parse-UnlockUnix $Snap.LatestLimitError.Message $Snap.LatestLimitError.Time $Snap.RateLimits
        if ($now -lt $unlockUnix) {
            $r = [DateTimeOffset]::FromUnixTimeSeconds($unlockUnix).LocalDateTime.ToString('MM-dd HH:mm')
            return "usage_limit_exceeded at $($Snap.LatestLimitError.Time.LocalDateTime.ToString('HH:mm')), resets around $r"
        }
    }
    foreach ($w in @(Get-QuotaWindows $Snap.RateLimits)) {
        if (-not $w.Expired -and $w.Used -ge $QuotaGuardPercent) {
            return "$($w.Label) quota $($w.Used)% used (>= guard $QuotaGuardPercent%), resets $($w.Reset)"
        }
    }
    $null
}

function Save-QuotaLock([string]$Reason, [string]$ErrMsg, $RlFallback) {
    $nowDto = [DateTimeOffset]::Now
    $unlock = Parse-UnlockUnix $ErrMsg $nowDto $RlFallback
    @{
        blocked_until_unix = $unlock
        recorded_unix      = $nowDto.ToUnixTimeSeconds()
        reason             = $Reason
        message            = $ErrMsg
    } | ConvertTo-Json | Set-Content -LiteralPath $quotaStateFile -Encoding utf8
}

function Clear-QuotaLock {
    if (Test-Path -LiteralPath $quotaStateFile) { Remove-Item -LiteralPath $quotaStateFile -Force -ErrorAction SilentlyContinue }
}

function Join-CliArgs([string[]]$Items) {
    ($Items | ForEach-Object { if ($_ -eq '' -or $_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
}

function Limit([string]$s, [int]$n) {
    if (-not $s) { return '' }
    if ($s.Length -gt $n) { $s.Substring(0, $n) + ' ...' } else { $s }
}

function Format-GoalLine($g) {
    if (-not $g) { return $null }
    $budget = if ($g.tokenBudget) { "$($g.tokensUsed)/$($g.tokenBudget)" } else { "$($g.tokensUsed)/unlimited" }
    $obj = Limit ([string]$g.objective) 120
    return "status=$($g.status) | tokens=$budget | time=$($g.timeUsedSeconds)s | objective=$obj"
}

function Invoke-CodexAttempt([string[]]$CliArgs, [string]$PromptFile, [int]$N) {
    $ev = Join-Path $runDir "events-$N.jsonl"
    $er = Join-Path $runDir "stderr-$N.log"
    $p = Start-Process -FilePath $codexCmd.Source -ArgumentList (Join-CliArgs $CliArgs) -WorkingDirectory $WorkDir `
        -RedirectStandardInput $PromptFile -RedirectStandardOutput $ev -RedirectStandardError $er -NoNewWindow -PassThru
    $null = $p.Handle
    $timedOut = -not $p.WaitForExit([int]($TimeoutMinutes * 60 * 1000))
    if ($timedOut) {
        & taskkill.exe /PID $p.Id /T /F *> $null
        $null = $p.WaitForExit(15000)
    }
    [pscustomobject]@{ ExitCode = $(if ($timedOut) { -1 } else { $p.ExitCode }); TimedOut = $timedOut; Events = $ev; Stderr = $er }
}

function Get-AttemptModelSettings([string]$ThreadId, [string]$RequestedModel, [string]$RequestedEffort, $Config) {
    # The wrapper's config defaults seed new sessions, not existing ones.
    # Explicit parameters still apply on both initial attempts and retries.
    [pscustomobject]@{
        Model = if ($RequestedModel) { $RequestedModel } elseif (-not $ThreadId -and $Config) { $Config.model }
        Effort = if ($RequestedEffort) { $RequestedEffort } elseif (-not $ThreadId -and $Config) { $Config.effort }
    }
}

# Check the actual binary's command-specific help instead of assuming its version.
# A failed or timed-out probe uses the still-supported legacy config overrides.
# This is run once per exec/resume route, after the quota and safety gates, never
# for the app-server transport. No prompt is submitted.
function Get-ExecCapabilities([string]$CodexPath, [bool]$Resume, [string]$ProbeDir) {
    $tag = if ($Resume) { 'resume' } else { 'exec' }
    $out = Join-Path $ProbeDir "cli-help-$tag.txt"
    $err = Join-Path $ProbeDir "cli-help-$tag.stderr.log"
    $cap = [pscustomobject]@{ Effort = $false; ApprovalsReviewer = $false }
    $helpArgs = if ($Resume) { @('exec', 'resume', '--help') } else { @('exec', '--help') }
    $probe = $null
    try {
        $probe = Start-Process -FilePath $CodexPath -ArgumentList $helpArgs -WorkingDirectory $WorkDir `
            -RedirectStandardOutput $out -RedirectStandardError $err -NoNewWindow -PassThru
        $null = $probe.Handle
        if (-not $probe.WaitForExit(10000)) {
            Stop-Process -Id $probe.Id -Force -ErrorAction SilentlyContinue
            return $cap
        }
        if ($probe.ExitCode -ne 0) { return $cap }
        $helpText = Get-Content -LiteralPath $out -Raw -Encoding utf8
        $cap.Effort = $helpText -match '(?m)^\s*(?:-[a-zA-Z],\s*)?--effort(?:\s|=|$)'
        $cap.ApprovalsReviewer = $helpText -match '(?m)^\s*(?:-[a-zA-Z],\s*)?--approvals-reviewer(?:\s|=|$)'
    } catch {
        # Older/unusual CLI distributions must retain the previous behavior.
        return $cap
    } finally {
        if ($probe) { $probe.Dispose() }
    }
    $cap
}

function Get-ExecModelArgs($ModelSettings, $Capabilities) {
    if ($ModelSettings.Model) { '-m'; $ModelSettings.Model }
    if ($ModelSettings.Effort) {
        if ($Capabilities.Effort) { '--effort'; $ModelSettings.Effort }
        else { '-c'; "model_reasoning_effort=$($ModelSettings.Effort)" }
    }
}

function Get-ExecReviewerArgs($Capabilities) {
    # Keep the approval policy unchanged; do not combine the native reviewer
    # flag with --approve-for-me, which already configures review and sandbox.
    '-c'; 'approval_policy=on-request'
    if ($Capabilities.ApprovalsReviewer) { '--approvals-reviewer'; 'auto-review' }
    else { '-c'; 'approvals_reviewer=auto_review' }
}

function Invoke-AppRunnerAttempt([string]$Tag, [string]$PromptFile, [string]$ThreadId, $ModelSettings) {
    $ev = Join-Path $runDir "events-$Tag.jsonl"
    $er = Join-Path $runDir "stderr-$Tag.log"
    $inJson = Join-Path $runDir "runner-input-$Tag.json"
    $outJson = Join-Path $runDir "runner-result-$Tag.json"

    $payload = @{
        codexBin            = $codexCmd.Source
        workDir             = $WorkDir
        runDir              = $runDir
        eventsFile          = $ev
        stderrFile          = $er
        lastMessageFile     = $lastMsg
        approvalsFile       = $approvalsFile
        pendingApprovalFile = $pendingApprovalFile
        resultFile          = $outJson
        sessionId           = if ($ThreadId) { $ThreadId } else { $null }
        promptFile          = if ($PromptFile) { $PromptFile } else { $null }
        model               = $ModelSettings.Model
        effort              = $ModelSettings.Effort
        sandbox             = $Sandbox
        approvalMode        = $ApprovalMode
        allowNetwork        = [bool]$Network
        allowedExtraDirs    = @($resolvedAddDirs)
        timeoutMinutes      = $TimeoutMinutes
        approvalPolicyConfig = @{
            onUncertain             = $OnUncertain
            allowWriteOutsideWorkdir = $allowWriteOutside
            allowGitPush            = $allowGitPush
            allowNetworkHosts       = @($allowNetworkHosts)
            extraAllowPatterns      = @($extraAllowPatterns)
            extraDenyPatterns       = @($extraDenyPatterns)
        }
        goal                = @{
            enabled              = [bool]$isGoalMode
            action               = if ($GoalAction) { $GoalAction } else { $null }
            objective            = if ($Goal) { $Goal } else { $null }
            tokenBudget          = if ($GoalTokenBudget -gt 0) { [long]$GoalTokenBudget } else { $null }
            maxContinuationTurns = [int]$MaxGoalTurns
            autoTurnGraceMs      = [int]$autoTurnGraceMs
        }
    }
    [IO.File]::WriteAllText($inJson, ($payload | ConvertTo-Json -Depth 10), $utf8)

    $runnerOut = Join-Path $runDir "runner-stdout-$Tag.log"
    $runnerErr = Join-Path $runDir "runner-stderr-$Tag.log"
    $argStr = Join-CliArgs @($runnerScript, '--config', $inJson)
    $p = Start-Process -FilePath $nodeCmd.Source -ArgumentList $argStr -WorkingDirectory $WorkDir `
        -RedirectStandardOutput $runnerOut -RedirectStandardError $runnerErr -NoNewWindow -PassThru
    $null = $p.Handle
    $psTimeoutMs = [int](($TimeoutMinutes + 1) * 60 * 1000)
    $timedOut = -not $p.WaitForExit($psTimeoutMs)
    if ($timedOut) {
        & taskkill.exe /PID $p.Id /T /F *> $null
        $null = $p.WaitForExit(15000)
    }
    $resObj = $null
    if (Test-Path -LiteralPath $outJson) {
        try { $resObj = Get-Content -LiteralPath $outJson -Raw -Encoding utf8 | ConvertFrom-Json } catch {}
    }
    [pscustomobject]@{
        ExitCode = $(if ($timedOut) { -1 } else { $p.ExitCode })
        TimedOut = $timedOut
        Events   = $ev
        Stderr   = $er
        RunnerErr = $runnerErr
        Result   = $resObj
    }
}

function Read-Events([string]$Path) {
    $r = [pscustomobject]@{ Thread = $null; Usage = $null; Completed = $false; Errors = [Collections.Generic.List[string]]::new()
        Messages = [Collections.Generic.List[string]]::new(); Todo = $null; Files = [Collections.Generic.List[string]]::new() }
    if (-not (Test-Path -LiteralPath $Path)) { return $r }
    foreach ($line in Get-Content -LiteralPath $Path -Encoding utf8) {
        if ($line -notmatch '^\s*\{') { continue }
        try { $e = $line | ConvertFrom-Json } catch { continue }
        switch ($e.type) {
            'thread.started' { $r.Thread = $e.thread_id }
            'turn.completed' { $r.Completed = $true; $r.Usage = $e.usage }
            'turn.failed' { $r.Errors.Add([string]$e.error.message) }
            'error' { $r.Errors.Add([string]$e.message) }
            { $_ -in 'item.completed', 'item.updated', 'item.started' } {
                $it = $e.item
                if ($it.type -eq 'todo_list') { $r.Todo = $it.items }
                elseif ($e.type -eq 'item.completed') {
                    switch ($it.type) {
                        'agent_message' { $r.Messages.Add([string]$it.text) }
                        'file_change' { foreach ($c in $it.changes) { $r.Files.Add("$($c.kind) $($c.path)") } }
                        'error' { $r.Errors.Add([string]$it.message) }
                    }
                }
            }
        }
    }
    $r
}

function Get-Status($Attempt, $Parsed, $Rl) {
    if ($Attempt.TimedOut) { return 'timeout' }
    if ($Attempt.ExitCode -eq 0 -and $Parsed.Completed) { return 'ok' }
    $stderrTail = (Get-Content -LiteralPath $Attempt.Stderr -Tail 60 -Encoding utf8 -ErrorAction SilentlyContinue) -join "`n"
    $text = ($Parsed.Errors -join "`n") + "`n" + $stderrTail
    if ($Rl -and $Rl.rate_limit_reached_type) { return 'quota_exhausted' }
    if ($text -match '(?i)usage limit|rate.?limit|quota|\b429\b|too many requests|purchase more credits|try again (in|at)') { return 'quota_exhausted' }
    if ($text -match '(?i)\b401\b|unauthori[sz]ed|not logged in|codex login|authenticat|token (has )?expired|refresh token') { return 'auth' }
    if ($text -match '(?i)stream (disconnected|error|closed)|connection (reset|refused|closed|error)|network|timed? ?out|econnreset|\b50[0234]\b|overloaded|server error|reconnect') { return 'transient' }
    if (-not $Parsed.Completed -and $Parsed.Errors.Count -eq 0) { return 'interrupted' }
    'failed'
}

# ---------------------------------- goal control-only path ----------------------------------
if ($isGoalControlOnly) {
    $att = Invoke-AppRunnerAttempt 'goal' $null $SessionId
    $res = $att.Result
    $gStatus = if ($res -and $res.status) { [string]$res.status } else { 'failed' }
    $gLine = if ($res) { Format-GoalLine $res.goal } else { $null }

    @{ status = $gStatus; engine = 'codex-cli-rpc'; session_id = $SessionId; goal = if ($res) { $res.goal } else { $null }; run_dir = $runDir } |
        ConvertTo-Json -Depth 10 | Set-Content (Join-Path $runDir 'status.json') -Encoding utf8

    Write-Output '=== codex-worker report ==='
    Write-Output "status    : $gStatus"
    Write-Output 'engine    : codex-cli-rpc'
    Write-Output "session_id: $SessionId"
    if ($gLine) { Write-Output "goal      : $gLine" }
    elseif ($GoalAction -eq 'clear') { Write-Output 'goal      : (cleared)' }
    else { Write-Output 'goal      : (none)' }
    Write-Output "run_dir   : $runDir"
    if ($gStatus -ne 'ok' -and $res -and $res.errors) {
        Write-Output '--- errors ---'
        $res.errors | ForEach-Object { Write-Output ('- ' + (Limit $_ 300)) }
    }
    if ($gStatus -eq 'ok') { exit 0 } else { exit 1 }
}

# ---------------------------------- pre-check ----------------------------------
$snap = Get-RecentQuotaSnapshot
$blockReason = Get-QuotaBlockReason $snap
if ($blockReason -and -not $Force) {
    @{ status = 'quota_exhausted'; stage = 'precheck'; reason = $blockReason } | ConvertTo-Json | Set-Content (Join-Path $runDir 'status.json') -Encoding utf8
    Write-Output '=== codex-worker report ==='
    Write-Output 'status    : quota_exhausted (pre-check, Codex was NOT started)'
    Write-Output "reason    : $blockReason"
    Write-Output "quota     : $(Format-Quota $snap.RateLimits)"
    if ($SessionId) { Write-Output "session_id: $SessionId" }
    Write-Output "run_dir   : $runDir"
    exit 10
}

# ---------------------------------- git baseline ----------------------------------
$inGit = (git -C $WorkDir rev-parse --is-inside-work-tree 2>$null) -eq 'true'
$baseline = $null
$untrackedBefore = @()
if ($inGit) {
    $head = git -C $WorkDir rev-parse --verify -q HEAD 2>$null
    $stash = git -C $WorkDir stash create 2>$null
    $baseline = if ($stash) { $stash } elseif ($head) { $head } else { $null }
    $untrackedBefore = @(git -C $WorkDir ls-files --others --exclude-standard 2>$null)
    @{ head = $head; baseline = $baseline; untracked_before = $untrackedBefore } | ConvertTo-Json |
        Set-Content (Join-Path $runDir 'baseline.json') -Encoding utf8
}

# ---------------------------------- run loop ----------------------------------
$engineLabel = if ($useAppServer) { 'codex-cli-rpc' } else { 'codex-exec' }
$opts = @('--json', '-o', $lastMsg)
if ($Worktree) { $opts += '--worktree' }
if ($SkipGitCheck) { $opts += '--skip-git-repo-check' }
if ($Network) { $opts += @('-c', 'sandbox_workspace_write.network_access=true') }

$thread = $SessionId
$started = Get-Date
$attemptNo = 0
$status = $null
$parsedAll = @()
$tokIn = 0; $tokCached = 0; $tokOut = 0
$rl = $null
$latestGoal = $null
$approvalsSummary = $null
$pendingApproval = $null
$lastAtt = $null
$execCapabilities = @{}

while ($true) {
    $attemptNo++
    $prompt = if ($attemptNo -eq 1) { $taskCopy } else { $continueFile }

    $isResumeAttempt = [bool]$thread
    $modelSettings = Get-AttemptModelSettings $thread $Model $Effort $cfg

    if ($useAppServer) {
        $att = Invoke-AppRunnerAttempt "$attemptNo" $prompt $thread $modelSettings
        $lastAtt = $att
        $res = $att.Result

        $errList = [Collections.Generic.List[string]]::new()
        $msgList = [Collections.Generic.List[string]]::new()
        $fileList = [Collections.Generic.List[string]]::new()
        $todoList = $null
        if ($res) {
            if ($res.thread_id) { $thread = [string]$res.thread_id }
            if ($res.tokens) {
                $tokIn += [long]$res.tokens.input_tokens
                $tokCached += [long]$res.tokens.cached_input_tokens
                $tokOut += [long]$res.tokens.output_tokens
            }
            if ($res.errors) { foreach ($e in $res.errors) { $errList.Add([string]$e) } }
            if ($res.last_message) { $msgList.Add([string]$res.last_message) }
            if ($res.files) { foreach ($f in $res.files) { $fileList.Add([string]$f) } }
            if ($res.todo) { $todoList = $res.todo }
            if ($res.goal) { $latestGoal = $res.goal }
            if ($res.approvals) { $approvalsSummary = $res.approvals }
            if ($res.pending_approval) { $pendingApproval = $res.pending_approval }
        } else {
            if (Test-Path -LiteralPath $att.RunnerErr) {
                $re = Get-Content -LiteralPath $att.RunnerErr -Tail 20 -Encoding utf8 -ErrorAction SilentlyContinue
                if ($re) { $errList.Add(($re -join "`n")) }
            }
        }
        $parsedAll += [pscustomobject]@{
            Thread    = $thread
            Errors    = $errList
            Messages  = $msgList
            Todo      = $todoList
            Files     = $fileList
            Completed = ($res -and $res.status -in 'ok', 'goal_paused')
        }

        $rlFile = if ($thread) { (Find-SessionFiles "*$thread*.jsonl" 3 | Select-Object -First 1).FullName } else { $null }
        $rlHit = Get-LatestValidRateLimits $rlFile
        $rl = if ($rlHit) { $rlHit.RateLimits } else { $null }

        $status = if ($att.TimedOut) { 'timeout' } elseif ($res -and $res.status) { [string]$res.status } else { 'failed' }
    } else {
        $route = if ($isResumeAttempt) { 'resume' } else { 'exec' }
        if (-not $execCapabilities.ContainsKey($route)) {
            $execCapabilities[$route] = Get-ExecCapabilities $codexCmd.Source $isResumeAttempt $runDir
        }
        $capabilities = $execCapabilities[$route]
        $attemptOpts = $opts + @(Get-ExecModelArgs $modelSettings $capabilities)
        if (-not $thread) {
            $prompt = $taskCopy
            $execArgs = @('exec', '-C', $WorkDir)
            if ($ApprovalMode -eq 'none') {
                $execArgs += '--dangerously-bypass-approvals-and-sandbox'
            } elseif ($ApprovalMode -eq 'codex-auto') {
                if ($Sandbox -eq 'workspace-write') {
                    $execArgs += '--approve-for-me'
                } else {
                    $execArgs += @('-s', $Sandbox) + @(Get-ExecReviewerArgs $capabilities)
                }
            } else {
                $execArgs += @('-s', $Sandbox)
            }
            foreach ($ad in $resolvedAddDirs) { $execArgs += @('--add-dir', $ad) }
            $cliArgs = $execArgs + $attemptOpts + @('-')
        } else {
            $resumeArgs = @('exec', 'resume')
            if ($ApprovalMode -eq 'none') {
                $resumeArgs += '--dangerously-bypass-approvals-and-sandbox'
            } elseif ($ApprovalMode -eq 'codex-auto') {
                $resumeArgs += @('-c', "sandbox_mode=$Sandbox") + @(Get-ExecReviewerArgs $capabilities)
            } else {
                $resumeArgs += @('-c', "sandbox_mode=$Sandbox")
            }
            $cliArgs = $resumeArgs + $attemptOpts + @($thread, '-')
        }
        $att = Invoke-CodexAttempt $cliArgs $prompt $attemptNo
        $lastAtt = $att
        $parsed = Read-Events $att.Events
        $parsedAll += $parsed
        if ($parsed.Thread) { $thread = $parsed.Thread }
        if ($parsed.Usage) { $tokIn += $parsed.Usage.input_tokens; $tokCached += $parsed.Usage.cached_input_tokens; $tokOut += $parsed.Usage.output_tokens }
        $rlFile = if ($thread) { (Find-SessionFiles "*$thread*.jsonl" 3 | Select-Object -First 1).FullName } else { $null }
        $rlHit = Get-LatestValidRateLimits $rlFile
        $rl = if ($rlHit) { $rlHit.RateLimits } else { $null }
        $status = Get-Status $att $parsed $rl
    }

    if ($status -in 'transient', 'interrupted' -and $attemptNo -le $MaxRetries) {
        Start-Sleep -Seconds (30 * $attemptNo * $attemptNo)
        continue
    }
    break
}

$elapsed = [int]((Get-Date) - $started).TotalSeconds
if (-not $rl) { $rl = $snap.RateLimits }

if ($status -in 'ok', 'goal_paused') { Clear-QuotaLock }
elseif ($status -eq 'quota_exhausted') {
    $firstErr = ($parsedAll | ForEach-Object { $_.Errors } | Where-Object { $_ } | Select-Object -Last 1)
    Save-QuotaLock 'quota_exhausted during run' ([string]$firstErr) $rl
}

$newUntracked = @()
if ($inGit) {
    $untrackedAfter = @(git -C $WorkDir ls-files --others --exclude-standard 2>$null)
    $newUntracked = @($untrackedAfter | Where-Object { $_ -notin $untrackedBefore })
}

$statusPayload = @{
    status        = $status
    engine        = $engineLabel
    approval_mode = $ApprovalMode
    session_id    = $thread
    baseline      = $baseline
    new_files     = $newUntracked
    attempts      = $attemptNo
    run_dir       = $runDir
}
if ($latestGoal) { $statusPayload.goal = $latestGoal }
if ($approvalsSummary) { $statusPayload.approvals_summary = $approvalsSummary }
$statusPayload | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $runDir 'status.json') -Encoding utf8

# ---------------------------------- report ----------------------------------
Write-Output '=== codex-worker report ==='
Write-Output "status    : $status"
Write-Output "engine    : $engineLabel"
Write-Output "approval  : $ApprovalMode (on_uncertain=$OnUncertain)"
Write-Output "session_id: $thread"
$fallbackLabel = if ($isResumeAttempt) { '(session)' } else { '(codex default)' }
Write-Output ("model     : {0} / effort={1}{2}{3}" -f $(if ($modelSettings.Model) { $modelSettings.Model } else { $fallbackLabel }), $(if ($modelSettings.Effort) { $modelSettings.Effort } else { $fallbackLabel }), $(if ($Subagents) { ' [subagents=on]' } else { '' }), $(if ($isGoalMode) { ' [goal=on]' } else { '' }))
Write-Output "attempts  : $attemptNo   elapsed_s: $elapsed"
Write-Output "quota     : $(Format-Quota $rl)"
$gLine = Format-GoalLine $latestGoal
if ($gLine) { Write-Output "goal      : $gLine" }
if ($baseline) { Write-Output "baseline  : $baseline   (git diff $baseline = tracked changes made by Codex in this run)" }
Write-Output "run_dir   : $runDir"
if ($tokIn) { Write-Output "codex_tokens: input=$tokIn cached=$tokCached output=$tokOut" }

if ($approvalsSummary -and $approvalsSummary.total -gt 0) {
    Write-Output '--- approval review summary ---'
    Write-Output ("total={0} approved={1} partial={2} denied={3} paused={4}" -f $approvalsSummary.total, $approvalsSummary.approved, $approvalsSummary.partial_approved, $approvalsSummary.denied, $approvalsSummary.paused)
    foreach ($it in @($approvalsSummary.items | Select-Object -First 15)) {
        Write-Output ("- [{0}/{1}] {2} -> {3}" -f $it.outcome, $it.riskLevel, (Limit $it.summary 100), (Limit $it.reason 120))
    }
    Write-Output "log: $approvalsFile"
}

if ($status -eq 'needs_approval' -and $pendingApproval) {
    Write-Output '--- pending approval (requires supervisor decision) ---'
    Write-Output "method  : $($pendingApproval.method)"
    Write-Output "risk    : $($pendingApproval.riskLevel)"
    Write-Output "summary : $($pendingApproval.summary)"
    Write-Output "reason  : $($pendingApproval.reason)"
    Write-Output "file    : $pendingApprovalFile"
}

if ($status -in 'ok', 'goal_paused') {
    Write-Output '--- codex final message ---'
    if ((Test-Path -LiteralPath $lastMsg) -and (Get-Item -LiteralPath $lastMsg).Length -gt 0) {
        Get-Content -LiteralPath $lastMsg -Raw -Encoding utf8
    } else { Write-Output '(no final message)' }
} else {
    $errs = @($parsedAll | ForEach-Object { $_.Errors } | Where-Object { $_ } | Select-Object -Unique -Last 5)
    if ($errs) {
        Write-Output '--- errors ---'
        $errs | ForEach-Object { Write-Output ('- ' + (Limit $_ 300)) }
    } elseif ($lastAtt -and (Test-Path -LiteralPath $lastAtt.Stderr)) {
        Write-Output '--- stderr (last 20 lines of final attempt) ---'
        Get-Content -LiteralPath $lastAtt.Stderr -Tail 20 -Encoding utf8 -ErrorAction SilentlyContinue
    }
    Write-Output '--- progress before stopping (for takeover) ---'
    $todo = ($parsedAll | Where-Object { $_.Todo } | Select-Object -Last 1).Todo
    if ($todo) { $todo | ForEach-Object { Write-Output ('[{0}] {1}' -f $(if ($_.completed) { 'x' } else { ' ' }), $_.text) } }
    $files = @($parsedAll | ForEach-Object { $_.Files } | Select-Object -Unique)
    if ($files) { Write-Output 'files touched:'; $files | Select-Object -First 40 | ForEach-Object { Write-Output "  $_" } }
    if ($newUntracked) { Write-Output 'new untracked files:'; $newUntracked | Select-Object -First 40 | ForEach-Object { Write-Output "  $_" } }
    $lastAgentMsg = ($parsedAll | ForEach-Object { $_.Messages } | Where-Object { $_ } | Select-Object -Last 1)
    if ($lastAgentMsg) { Write-Output ('last codex message: ' + (Limit $lastAgentMsg 800)) }
    if (-not $todo -and -not $files -and -not $newUntracked -and -not $lastAgentMsg) { Write-Output '(no progress recorded)' }
}

if ($inGit) {
    Write-Output '--- git status --short (max 60 lines) ---'
    git -C $WorkDir status --short | Select-Object -First 60
    Write-Output '--- git diff --stat ---'
    git -C $WorkDir diff --stat | Select-Object -Last 40
}

$code = switch ($status) {
    'ok'                  { 0 }
    'goal_paused'         { 0 }
    'quota_exhausted'     { 10 }
    'auth'                { 11 }
    'transient'           { 12 }
    'timeout'             { 13 }
    'interrupted'         { 14 }
    'needs_approval'      { 15 }
    'approval_required'   { 16 }
    'goal_blocked'        { 17 }
    'goal_budget_limited' { 18 }
    'goal_max_turns'      { 19 }
    default               { 1 }
}
exit $code
