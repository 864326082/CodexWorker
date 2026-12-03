<#
.SYNOPSIS
  Delegate a task to the local Codex CLI (`codex exec`) and print a compact report for the
  supervising agent: status, session id, quota, baseline, Codex's final message, git changes.

  Robustness features:
    - Quota pre-check (reads ~/.codex/sessions + local quota-state.json) -> refuses immediately
      without wasting time/requests when quota is already exhausted.
    - Git baseline snapshot before Codex touches anything (git diff <baseline> = Codex's changes),
      plus newly created untracked files tracking.
    - Watchdog timeout that kills the whole Codex process tree (`taskkill /T /F`).
    - Failure classification: ok / quota_exhausted / auth / transient / interrupted / timeout / failed.
    - Automatic resume of the same session on transient / interrupted failures.
    - Progress summary (todo list, touched files, last message) so the supervisor can take over cleanly.

  Exit codes: 0 ok, 10 quota_exhausted, 11 auth, 12 transient, 13 timeout, 14 interrupted, 1 failed.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$TaskFile,
    [Parameter(Mandatory)][string]$WorkDir,
    [string]$OutDir,
    [string]$SessionId,
    [ValidateSet('read-only', 'workspace-write')][string]$Sandbox = 'workspace-write',
    [string]$Model,
    [ValidateSet('low', 'medium', 'high', 'xhigh', 'max', 'ultra')][string]$Effort,
    [double]$TimeoutMinutes = 0,
    [int]$MaxRetries = -1,
    [double]$QuotaGuardPercent = 0,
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

$codexCmd = Get-Command codex.cmd -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $codexCmd) {
    Write-Output 'status    : failed'
    Write-Output 'ERROR: codex CLI not found. Install with: npm i -g @openai/codex'
    exit 1
}

$WorkDir = (Resolve-Path -LiteralPath $WorkDir).Path
$TaskFile = (Resolve-Path -LiteralPath $TaskFile).Path

# ---- Settings: script params > <skill>/config.json > built-in defaults / ~/.codex/config.toml ----
$cfg = $null
$cfgPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'config.json'
if (Test-Path -LiteralPath $cfgPath) { $cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding utf8 | ConvertFrom-Json }
if (-not $Model -and $cfg.model) { $Model = $cfg.model }
if (-not $Effort -and $cfg.effort) { $Effort = $cfg.effort }
if ($TimeoutMinutes -le 0) { $TimeoutMinutes = if ($cfg.timeout_minutes) { [double]$cfg.timeout_minutes } else { 90 } }
if ($MaxRetries -lt 0) { $MaxRetries = if ($null -ne $cfg.max_retries) { [int]$cfg.max_retries } else { 2 } }
if ($QuotaGuardPercent -le 0) { $QuotaGuardPercent = if ($cfg.quota_guard_percent) { [double]$cfg.quota_guard_percent } else { 98 } }

$workerHome = Join-Path $HOME '.codex-worker'
if (-not $OutDir) { $OutDir = Join-Path $workerHome 'runs' }
$quotaStateFile = Join-Path $workerHome 'quota-state.json'
New-Item -ItemType Directory -Force -Path $workerHome | Out-Null

$runDir = Join-Path $OutDir ("run-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Force -Path $runDir | Out-Null
$lastMsg = Join-Path $runDir 'last-message.md'
$taskCopy = Join-Path $runDir 'task.md'
$taskText = Get-Content -LiteralPath $TaskFile -Raw -Encoding utf8
$guardPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'resources\guardrails.md'
$subagentsPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'resources\subagents.md'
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
$continueFile = Join-Path $runDir 'continue.md'
[IO.File]::WriteAllText($continueFile, "上一次执行意外中断了。请先用 git status / git diff 检查当前已有的改动，再继续完成原任务，不要重复已完成的部分。最终回复格式与原任务要求一致。", $utf8)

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
            return $dto.AddSeconds(60).ToUnixTimeSeconds()  # +60s grace margin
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
    $RefTime.ToUnixTimeSeconds() + 300  # conservative 5-min fallback if time string wasn't parseable
}

function Get-RecentQuotaSnapshot {
    $files = @(Find-SessionFiles '*.jsonl' 15)
    $bestRl = $null; $bestRlTime = [DateTimeOffset]::MinValue
    $latestErr = $null; $latestOkTime = [DateTimeOffset]::MinValue

    foreach ($f in $files) {
        # Rate limits with actual window data (skip empty primary=null/secondary=null stubs)
        $rlHit = Get-LatestValidRateLimits $f.FullName
        if ($rlHit) {
            $t = Parse-Timestamp $rlHit.Timestamp $f.LastWriteTime
            if ($t -gt $bestRlTime) { $bestRl = $rlHit.RateLimits; $bestRlTime = $t }
        }
        # Most recent explicit usage limit failure across sessions (covers Codex App too)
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
        # Most recent actual successful model response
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

    # 1. Local lock written by a previous run-codex.ps1 quota failure
    if (Test-Path -LiteralPath $quotaStateFile) {
        try {
            $st = Get-Content -LiteralPath $quotaStateFile -Raw -Encoding utf8 | ConvertFrom-Json
            if ($st.blocked_until_unix -and [long]$st.blocked_until_unix -gt $now -and (-not $Snap.LatestOkTime -or $Snap.LatestOkTime.ToUnixTimeSeconds() -le [long]$st.recorded_unix)) {
                $r = [DateTimeOffset]::FromUnixTimeSeconds([long]$st.blocked_until_unix).LocalDateTime.ToString('MM-dd HH:mm')
                return "cached quota lock until $r ($($st.reason))"
            }
        } catch {}
    }

    # 2. Recent usage_limit_exceeded event in ~/.codex/sessions (including Codex App)
    if ($Snap.LatestLimitError -and $Snap.LatestLimitError.Time -gt $Snap.LatestOkTime) {
        $unlockUnix = Parse-UnlockUnix $Snap.LatestLimitError.Message $Snap.LatestLimitError.Time $Snap.RateLimits
        if ($now -lt $unlockUnix) {
            $r = [DateTimeOffset]::FromUnixTimeSeconds($unlockUnix).LocalDateTime.ToString('MM-dd HH:mm')
            return "usage_limit_exceeded at $($Snap.LatestLimitError.Time.LocalDateTime.ToString('HH:mm')), resets around $r"
        }
    }

    # 3. Quota percentage guard from last non-null rate_limits window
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

function Invoke-CodexAttempt([string[]]$CliArgs, [string]$PromptFile, [int]$N) {
    $ev = Join-Path $runDir "events-$N.jsonl"
    $er = Join-Path $runDir "stderr-$N.log"
    $p = Start-Process -FilePath $codexCmd.Source -ArgumentList (Join-CliArgs $CliArgs) -WorkingDirectory $WorkDir `
        -RedirectStandardInput $PromptFile -RedirectStandardOutput $ev -RedirectStandardError $er -NoNewWindow -PassThru
    $null = $p.Handle  # cache handle so ExitCode is available later
    $timedOut = -not $p.WaitForExit([int]($TimeoutMinutes * 60 * 1000))
    if ($timedOut) {
        & taskkill.exe /PID $p.Id /T /F *> $null
        $null = $p.WaitForExit(15000)
    }
    [pscustomobject]@{ ExitCode = $(if ($timedOut) { -1 } else { $p.ExitCode }); TimedOut = $timedOut; Events = $ev; Stderr = $er }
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
$opts = @('--json', '-o', $lastMsg)
if ($Model) { $opts += @('-m', $Model) }
if ($Effort) { $opts += @('-c', "model_reasoning_effort=$Effort") }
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
while ($true) {
    $attemptNo++
    $prompt = if ($attemptNo -eq 1) { $taskCopy } else { $continueFile }
    if (-not $thread) {
        $prompt = $taskCopy
        $cliArgs = @('exec', '-C', $WorkDir, '-s', $Sandbox) + $opts + @('-')
    } else {
        # `exec resume` has no -C / -s flags: sandbox via config, cwd via -WorkingDirectory.
        $cliArgs = @('exec', 'resume') + $opts + @('-c', "sandbox_mode=$Sandbox", $thread, '-')
    }
    $att = Invoke-CodexAttempt $cliArgs $prompt $attemptNo
    $parsed = Read-Events $att.Events
    $parsedAll += $parsed
    if ($parsed.Thread) { $thread = $parsed.Thread }
    if ($parsed.Usage) { $tokIn += $parsed.Usage.input_tokens; $tokCached += $parsed.Usage.cached_input_tokens; $tokOut += $parsed.Usage.output_tokens }
    $rlFile = if ($thread) { (Find-SessionFiles "*$thread*.jsonl" 3 | Select-Object -First 1).FullName } else { $null }
    $rlHit = Get-LatestValidRateLimits $rlFile
    $rl = if ($rlHit) { $rlHit.RateLimits } else { $null }
    $status = Get-Status $att $parsed $rl
    if ($status -in 'transient', 'interrupted' -and $attemptNo -le $MaxRetries) {
        Start-Sleep -Seconds (30 * $attemptNo * $attemptNo)
        continue
    }
    break
}
$elapsed = [int]((Get-Date) - $started).TotalSeconds
if (-not $rl) { $rl = $snap.RateLimits }

if ($status -eq 'ok') { Clear-QuotaLock }
elseif ($status -eq 'quota_exhausted') {
    $firstErr = ($parsedAll | ForEach-Object { $_.Errors } | Where-Object { $_ } | Select-Object -Last 1)
    Save-QuotaLock 'quota_exhausted during run' ([string]$firstErr) $rl
}

$newUntracked = @()
if ($inGit) {
    $untrackedAfter = @(git -C $WorkDir ls-files --others --exclude-standard 2>$null)
    $newUntracked = @($untrackedAfter | Where-Object { $_ -notin $untrackedBefore })
}

@{ status = $status; session_id = $thread; baseline = $baseline; new_files = $newUntracked; attempts = $attemptNo; run_dir = $runDir } |
    ConvertTo-Json | Set-Content (Join-Path $runDir 'status.json') -Encoding utf8

# ---------------------------------- report ----------------------------------
function Limit([string]$s, [int]$n) { if ($s.Length -gt $n) { $s.Substring(0, $n) + ' ...' } else { $s } }

Write-Output '=== codex-worker report ==='
Write-Output "status    : $status"
Write-Output "session_id: $thread"
Write-Output ("model     : {0} / effort={1}{2}" -f $(if ($Model) { $Model } else { '(codex default)' }), $(if ($Effort) { $Effort } else { '(codex default)' }), $(if ($Subagents) { ' [subagents=on]' } else { '' }))
Write-Output "attempts  : $attemptNo   elapsed_s: $elapsed"
Write-Output "quota     : $(Format-Quota $rl)"
if ($baseline) { Write-Output "baseline  : $baseline   (git diff $baseline = tracked changes made by Codex in this run)" }
Write-Output "run_dir   : $runDir"
if ($tokIn) { Write-Output "codex_tokens: input=$tokIn cached=$tokCached output=$tokOut" }

if ($status -eq 'ok') {
    Write-Output '--- codex final message ---'
    if ((Test-Path -LiteralPath $lastMsg) -and (Get-Item -LiteralPath $lastMsg).Length -gt 0) {
        Get-Content -LiteralPath $lastMsg -Raw -Encoding utf8
    } else { Write-Output '(no final message)' }
} else {
    $errs = @($parsedAll | ForEach-Object { $_.Errors } | Where-Object { $_ } | Select-Object -Unique -Last 5)
    if ($errs) {
        Write-Output '--- errors ---'
        $errs | ForEach-Object { Write-Output ('- ' + (Limit $_ 300)) }
    } else {
        Write-Output '--- stderr (last 20 lines of final attempt) ---'
        Get-Content -LiteralPath $att.Stderr -Tail 20 -Encoding utf8 -ErrorAction SilentlyContinue
    }
    Write-Output '--- progress before stopping (for takeover) ---'
    $todo = ($parsedAll | Where-Object { $_.Todo } | Select-Object -Last 1).Todo
    if ($todo) { $todo | ForEach-Object { Write-Output ('[{0}] {1}' -f $(if ($_.completed) { 'x' } else { ' ' }), $_.text) } }
    $files = @($parsedAll | ForEach-Object { $_.Files } | Select-Object -Unique)
    if ($files) { Write-Output 'files touched:'; $files | Select-Object -First 40 | ForEach-Object { Write-Output "  $_" } }
    if ($newUntracked) { Write-Output 'new untracked files:'; $newUntracked | Select-Object -First 40 | ForEach-Object { Write-Output "  $_" } }
    $lastAgentMsg = ($parsedAll | ForEach-Object { $_.Messages } | Select-Object -Last 1)
    if ($lastAgentMsg) { Write-Output ('last codex message: ' + (Limit $lastAgentMsg 800)) }
    if (-not $todo -and -not $files -and -not $newUntracked -and -not $lastAgentMsg) { Write-Output '(no progress recorded)' }
}

if ($inGit) {
    Write-Output '--- git status --short (max 60 lines) ---'
    git -C $WorkDir status --short | Select-Object -First 60
    Write-Output '--- git diff --stat ---'
    git -C $WorkDir diff --stat | Select-Object -Last 40
}

$code = switch ($status) { 'ok' { 0 } 'quota_exhausted' { 10 } 'auth' { 11 } 'transient' { 12 } 'timeout' { 13 } 'interrupted' { 14 } default { 1 } }
exit $code
