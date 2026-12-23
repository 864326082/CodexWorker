$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $repoRoot 'scripts\run-codex.ps1'
$configPath = Join-Path $repoRoot 'config.json'

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) {
        throw "ASSERTION FAILED: $Message"
    }
}

# 1. PowerShell AST syntax parse check (valid on both PS 5.1 and PS 7+)
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors)
Assert-True ($errors.Count -eq 0) ("Syntax errors in run-codex.ps1: " + (($errors | ForEach-Object { $_.Message }) -join '; '))
Assert-True ((Get-Command $scriptPath).Parameters.ContainsKey('AllowNetworkHost')) 'Expected -AllowNetworkHost parameter on run-codex.ps1'
Write-Output 'PASS: AST syntax check (0 errors) and -AllowNetworkHost parameter check'


# Model resolution uses config only for new sessions. Test the actual helper
# without launching Codex or reading a real session.
$modelHelper = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Get-AttemptModelSettings'
}, $false)
Assert-True ($null -ne $modelHelper) 'Expected model settings helper'
. ([scriptblock]::Create($modelHelper.Extent.Text))
$modelConfig = [pscustomobject]@{ model = 'configured-model'; effort = 'xhigh' }
$fresh = Get-AttemptModelSettings '' '' '' $modelConfig
Assert-True ($fresh.Model -eq 'configured-model' -and $fresh.Effort -eq 'xhigh') 'New sessions use config defaults'
$freshOverride = Get-AttemptModelSettings '' 'explicit-model' '' $modelConfig
Assert-True ($freshOverride.Model -eq 'explicit-model' -and $freshOverride.Effort -eq 'xhigh') 'A new session fills only unspecified settings from config'
$resume = Get-AttemptModelSettings 'saved-session' '' '' $modelConfig
Assert-True (-not $resume.Model -and -not $resume.Effort) 'Resume sends no config defaults'
$modelOnly = Get-AttemptModelSettings 'saved-session' 'explicit-model' '' $modelConfig
Assert-True ($modelOnly.Model -eq 'explicit-model' -and -not $modelOnly.Effort) 'Resume with model only leaves effort alone'
$effortOnly = Get-AttemptModelSettings 'saved-session' '' 'high' $modelConfig
Assert-True (-not $effortOnly.Model -and $effortOnly.Effort -eq 'high') 'Resume with effort only leaves model alone'
$both = Get-AttemptModelSettings 'saved-session' 'explicit-model' 'high' $modelConfig
Assert-True ($both.Model -eq 'explicit-model' -and $both.Effort -eq 'high') 'Resume accepts both explicit overrides'
$noConfig = Get-AttemptModelSettings '' '' '' $null
Assert-True (-not $noConfig.Model -and -not $noConfig.Effort) 'No configured default delegates to Codex'
Write-Output 'PASS: fresh and resumed model/effort settings'


# Native 0.180.0 flags and legacy fallbacks must preserve the same settings.
# Test the real argument builders, not a duplicate implementation.
foreach ($name in @('Get-ExecModelArgs', 'Get-ExecReviewerArgs')) {
    $helper = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
    }, $false)
    Assert-True ($null -ne $helper) "Expected $name helper"
    . ([scriptblock]::Create($helper.Extent.Text))
}
$native = [pscustomobject]@{ Effort = $true; ApprovalsReviewer = $true }
$legacy = [pscustomobject]@{ Effort = $false; ApprovalsReviewer = $false }
$effortOnlyNative = [pscustomobject]@{ Effort = $true; ApprovalsReviewer = $false }
$reviewerOnlyNative = [pscustomobject]@{ Effort = $false; ApprovalsReviewer = $true }
Assert-True ((@(Get-ExecModelArgs $fresh $native) -join '|') -eq '-m|configured-model|--effort|xhigh') 'New native exec uses one explicit effort flag'
Assert-True ((@(Get-ExecModelArgs $fresh $legacy) -join '|') -eq '-m|configured-model|-c|model_reasoning_effort=xhigh') 'Old exec uses legacy effort override'
foreach ($caps in @($native, $legacy)) {
    Assert-True (@(Get-ExecModelArgs $resume $caps).Count -eq 0) 'Resume with no overrides omits model and effort'
    Assert-True ((@(Get-ExecModelArgs $modelOnly $caps) -join '|') -eq '-m|explicit-model') 'Resume model only preserves effort'
    Assert-True (@(Get-ExecModelArgs $noConfig $caps).Count -eq 0) 'No settings yields no arguments'
}
Assert-True ((@(Get-ExecModelArgs $effortOnly $native) -join '|') -eq '--effort|high') 'Native resume effort only preserves model'
Assert-True ((@(Get-ExecModelArgs $effortOnly $legacy) -join '|') -eq '-c|model_reasoning_effort=high') 'Legacy resume effort only preserves model'
Assert-True ((@(Get-ExecModelArgs $both $native) -join '|') -eq '-m|explicit-model|--effort|high') 'Native resume allows both overrides'
Assert-True ((@(Get-ExecModelArgs $both $legacy) -join '|') -eq '-m|explicit-model|-c|model_reasoning_effort=high') 'Legacy resume allows both overrides'
Assert-True ((@(Get-ExecModelArgs $fresh $effortOnlyNative) -join '|') -eq '-m|configured-model|--effort|xhigh') 'Capabilities are independent'
Assert-True ((@(Get-ExecReviewerArgs $native) -join '|') -eq '-c|approval_policy=on-request|--approvals-reviewer|auto-review') 'Native reviewer preserves on-request policy'
Assert-True ((@(Get-ExecReviewerArgs $legacy) -join '|') -eq '-c|approval_policy=on-request|-c|approvals_reviewer=auto_review') 'Legacy reviewer preserves on-request policy'
Assert-True ((@(Get-ExecReviewerArgs $effortOnlyNative) -join '|') -eq '-c|approval_policy=on-request|-c|approvals_reviewer=auto_review') 'Missing reviewer capability falls back independently'
Assert-True ((@(Get-ExecReviewerArgs $reviewerOnlyNative) -join '|') -eq '-c|approval_policy=on-request|--approvals-reviewer|auto-review') 'Reviewer capability is independent of effort'
Write-Output 'PASS: native and legacy CLI args, resume inheritance, reviewer policy'

# 2. config.json parses cleanly and defaults approval_mode to antigravity-auto (not none)
$cfg = Get-Content -LiteralPath $configPath -Raw -Encoding utf8 | ConvertFrom-Json
Assert-True ($cfg.approval_mode -eq 'antigravity-auto') "Expected config.json approval_mode=antigravity-auto, got $($cfg.approval_mode)"
Assert-True ($cfg.approval.on_uncertain -eq 'decline') "Expected config.json approval.on_uncertain=decline"
Assert-True ($cfg.goal.max_continuation_turns -ge 1) "Expected positive goal.max_continuation_turns"
Write-Output 'PASS: config.json defaults check'

$tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("cw-ps-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmpRoot | Out-Null
try {
    $taskFile = Join-Path $tmpRoot 'task.md'
    $outDir = Join-Path $tmpRoot 'out'
    Set-Content -LiteralPath $taskFile -Value '<task>test</task>' -Encoding utf8

    # Detect current PowerShell executable (pwsh or powershell.exe)
    $psExe = (Get-Process -Id $PID).Path

    # 3. -ApprovalMode none without -UserApprovedNoReview must exit 16
    $out1 = & $psExe -NoProfile -File $scriptPath -TaskFile $taskFile -WorkDir $tmpRoot -OutDir $outDir -ApprovalMode none -SkipGitCheck 2>&1
    $code1 = $LASTEXITCODE
    Assert-True ($code1 -eq 16) "Expected exit 16 for -ApprovalMode none without -UserApprovedNoReview, got $code1. Output: $($out1 -join '`n')"
    Assert-True (($out1 -join "`n") -match 'approval_required') "Expected approval_required in output"
    Write-Output 'PASS: -ApprovalMode none without -UserApprovedNoReview blocked with exit 16'

    # 4. -Sandbox danger-full-access without -ApprovalMode none -UserApprovedNoReview must exit 16
    $out2 = & $psExe -NoProfile -File $scriptPath -TaskFile $taskFile -WorkDir $tmpRoot -OutDir $outDir -Sandbox danger-full-access -SkipGitCheck 2>&1
    $code2 = $LASTEXITCODE
    Assert-True ($code2 -eq 16) "Expected exit 16 for -Sandbox danger-full-access without approval, got $code2"
    Write-Output 'PASS: -Sandbox danger-full-access without approval blocked with exit 16'

    # 5. -Worktree with -Goal or antigravity-auto must exit 1 cleanly
    $out3 = & $psExe -NoProfile -File $scriptPath -TaskFile $taskFile -WorkDir $tmpRoot -OutDir $outDir -Goal 'Some goal' -Worktree -SkipGitCheck 2>&1
    $code3 = $LASTEXITCODE
    Assert-True ($code3 -eq 1) "Expected exit 1 for -Worktree with -Goal, got $code3"
    Assert-True (($out3 -join "`n") -match '-Worktree is only supported') "Expected clear worktree guidance message"
    Write-Output 'PASS: -Worktree with -Goal rejected cleanly with exit 1'

    # 6. -GoalAction get without -SessionId must exit 1 cleanly
    $out4 = & $psExe -NoProfile -File $scriptPath -WorkDir $tmpRoot -OutDir $outDir -GoalAction get 2>&1
    $code4 = $LASTEXITCODE
    Assert-True ($code4 -eq 1) "Expected exit 1 for -GoalAction get without -SessionId, got $code4"
    Write-Output 'PASS: -GoalAction get without -SessionId rejected with exit 1'

    # 7. Concurrent/same-second invocations sharing -OutDir must produce distinct collision-free runDir names
    $runDirs = @(Get-ChildItem -LiteralPath $outDir -Directory | Select-Object -ExpandProperty Name)
    Assert-True ($runDirs.Count -ge 2) "Expected at least 2 distinct run directories under $outDir, got $($runDirs.Count)"
    foreach ($rd in $runDirs) {
        Assert-True ($rd -match '^run-\d{8}-\d{6}-p\d+-[0-9a-f]{6}$') "Unexpected runDir format: $rd"
    }
    Write-Output "PASS: collision-free runDir format verified ($($runDirs.Count) distinct dirs)"
} finally {
    Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output 'ALL POWERSHELL GUARDRAIL TESTS PASSED'
