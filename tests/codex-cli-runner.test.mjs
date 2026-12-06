import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const RUNNER_PATH = path.resolve(__dirname, '..', 'scripts', 'codex-cli-runner.mjs');

const MOCK_SERVER_CODE = String.raw`
import readline from 'node:readline';

const scenario = process.env.MOCK_SCENARIO || 'goal_complete';
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
let currentGoal = null;
const threadId = 'thread-mock-001';
let turnStartCount = 0;

function send(obj) {
  process.stdout.write(JSON.stringify(obj) + '\n');
}

rl.on('line', (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  if (msg.method === 'initialize') {
    send({ jsonrpc: '2.0', id: msg.id, result: { userAgent: 'mock-codex/0.174.0' } });
    return;
  }
  if (msg.method === 'initialized') return;

  if (msg.method === 'thread/start') {
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: {
        thread: { id: threadId },
        approvalPolicy: msg.params.approvalPolicy,
        approvalsReviewer: msg.params.approvalsReviewer || 'user',
        cwd: msg.params.cwd,
        model: msg.params.model || 'gpt-6.2-sol',
        modelProvider: 'openai',
        sandbox: { type: 'workspaceWrite' },
      },
    });
    return;
  }

  if (msg.method === 'thread/resume') {
    if (scenario === 'goal_get_existing') {
      currentGoal = {
        threadId,
        objective: 'Existing objective',
        status: 'active',
        tokenBudget: 50000,
        tokensUsed: 1200,
        timeUsedSeconds: 15,
        createdAt: 1000,
        updatedAt: 1015,
      };
    }
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: {
        thread: { id: msg.params.threadId },
        approvalPolicy: 'on-request',
        approvalsReviewer: 'user',
        cwd: msg.params.cwd,
        model: 'gpt-6.2-sol',
        modelProvider: 'openai',
        sandbox: { type: 'workspaceWrite' },
      },
    });
    return;
  }

  if (msg.method === 'thread/goal/set') {
    currentGoal = {
      threadId: msg.params.threadId,
      objective: msg.params.objective || currentGoal?.objective || 'Goal objective',
      status: msg.params.status || 'active',
      tokenBudget: msg.params.tokenBudget ?? currentGoal?.tokenBudget ?? null,
      tokensUsed: 0,
      timeUsedSeconds: 0,
      createdAt: 1000,
      updatedAt: 1001,
    };
    send({ jsonrpc: '2.0', id: msg.id, result: { goal: currentGoal } });
    send({ jsonrpc: '2.0', method: 'thread/goal/updated', params: { threadId, turnId: null, goal: currentGoal } });
    return;
  }

  if (msg.method === 'thread/goal/get') {
    if (scenario === 'goal_auto_turn_race' && turnStartCount === 1 && currentGoal?.status === 'active') {
      // Emit turn 2 started + fast completion WHILE thread/goal/get is in flight
      send({ jsonrpc: '2.0', method: 'turn/started', params: { threadId, turn: { id: 'turn-2', status: 'inProgress', items: [] } } });
      currentGoal = { ...currentGoal, status: 'complete', tokensUsed: 450 };
      send({ jsonrpc: '2.0', method: 'thread/goal/updated', params: { threadId, turnId: 'turn-2', goal: currentGoal } });
      send({
        jsonrpc: '2.0',
        method: 'item/completed',
        params: {
          completedAtMs: 40,
          threadId,
          turnId: 'turn-2',
          item: { type: 'agentMessage', id: 'm2', text: 'Auto turn completed (turnStarts=' + turnStartCount + ')' },
        },
      });
      send({
        jsonrpc: '2.0',
        method: 'turn/completed',
        params: { threadId, turn: { id: 'turn-2', status: 'completed', items: [] } },
      });
      setTimeout(() => {
        send({ jsonrpc: '2.0', id: msg.id, result: { goal: { ...currentGoal, status: 'active' } } });
      }, 20);
      return;
    }
    send({ jsonrpc: '2.0', id: msg.id, result: { goal: currentGoal } });
    return;
  }

  if (msg.method === 'thread/goal/clear') {
    currentGoal = null;
    send({ jsonrpc: '2.0', id: msg.id, result: { cleared: true } });
    send({ jsonrpc: '2.0', method: 'thread/goal/cleared', params: { threadId } });
    return;
  }

  if (msg.method === 'turn/interrupt') {
    send({ jsonrpc: '2.0', id: msg.id, result: {} });
    send({
      jsonrpc: '2.0',
      method: 'turn/completed',
      params: { threadId, turn: { id: msg.params.turnId, status: 'interrupted', items: [] } },
    });
    return;
  }

  if (msg.method === 'turn/start') {
    turnStartCount++;
    const turnId = 'turn-' + turnStartCount;
    send({ jsonrpc: '2.0', id: msg.id, result: { turn: { id: turnId, status: 'inProgress', items: [] } } });
    send({ jsonrpc: '2.0', method: 'turn/started', params: { threadId, turn: { id: turnId, status: 'inProgress', items: [] } } });

    if (scenario === 'codex_auto_guardian_audit') {
      send({
        jsonrpc: '2.0',
        method: 'item/autoApprovalReview/completed',
        params: {
          threadId,
          turnId,
          reviewId: 'rev-1',
          startedAtMs: 10,
          completedAtMs: 12,
          decisionSource: 'agent',
          action: { type: 'command', command: 'npm test', cwd: process.cwd(), source: 'shell' },
          review: { status: 'approved', riskLevel: 'low', rationale: 'Safe workspace test command' },
        },
      });
      send({
        jsonrpc: '2.0',
        method: 'item/autoApprovalReview/completed',
        params: {
          threadId,
          turnId,
          reviewId: 'rev-2',
          startedAtMs: 15,
          completedAtMs: 18,
          decisionSource: 'agent',
          action: { type: 'command', command: 'rm -rf /etc', cwd: process.cwd(), source: 'shell' },
          review: { status: 'denied', riskLevel: 'critical', rationale: 'Destructive root command' },
        },
      });
      send({
        jsonrpc: '2.0',
        method: 'item/completed',
        params: {
          completedAtMs: 25,
          threadId,
          turnId,
          item: { type: 'agentMessage', id: 'm-g', text: 'Guardian audit test completed.' },
        },
      });
      send({
        jsonrpc: '2.0',
        method: 'turn/completed',
        params: { threadId, turn: { id: turnId, status: 'completed', items: [] } },
      });
      return;
    }

    if (scenario === 'goal_auto_turn_race') {
      send({
        jsonrpc: '2.0',
        method: 'item/completed',
        params: {
          completedAtMs: 25,
          threadId,
          turnId,
          item: { type: 'agentMessage', id: 'm1', text: 'First turn done, auto turn pending' },
        },
      });
      send({
        jsonrpc: '2.0',
        method: 'turn/completed',
        params: { threadId, turn: { id: turnId, status: 'completed', items: [] } },
      });
      return;
    }

    if (scenario === 'goal_complete') {
      // 1. Safe command approval
      send({
        jsonrpc: '2.0',
        id: 'srv-1',
        method: 'item/commandExecution/requestApproval',
        params: { itemId: 'i1', threadId, turnId, startedAtMs: 10, command: 'npm test', cwd: process.cwd() },
      });
      // 2. Dangerous command approval
      send({
        jsonrpc: '2.0',
        id: 'srv-2',
        method: 'item/commandExecution/requestApproval',
        params: { itemId: 'i2', threadId, turnId, startedAtMs: 11, command: 'rm -rf /', cwd: process.cwd() },
      });
      return;
    }

    if (scenario === 'pause_uncertain') {
      send({
        jsonrpc: '2.0',
        id: 'srv-pause',
        method: 'item/commandExecution/requestApproval',
        params: { itemId: 'i9', threadId, turnId, startedAtMs: 10, command: 'weird-unknown-tool --run', cwd: process.cwd() },
      });
      return;
    }

    if (scenario === 'goal_blocked' || scenario === 'goal_budget_limited') {
      currentGoal = {
        ...currentGoal,
        status: scenario === 'goal_blocked' ? 'blocked' : 'budgetLimited',
        tokensUsed: 50000,
      };
      send({ jsonrpc: '2.0', method: 'thread/goal/updated', params: { threadId, turnId, goal: currentGoal } });
      send({
        jsonrpc: '2.0',
        method: 'item/completed',
        params: {
          completedAtMs: 20,
          threadId,
          turnId,
          item: { type: 'agentMessage', id: 'm1', text: 'Stopped on goal terminal state' },
        },
      });
      send({
        jsonrpc: '2.0',
        method: 'turn/completed',
        params: { threadId, turn: { id: turnId, status: 'completed', items: [] } },
      });
      return;
    }
  }

  // Responses to our server requests
  if (msg.id === 'srv-1') {
    if (msg.result?.decision !== 'accept') throw new Error('Expected accept for npm test');
    return;
  }
  if (msg.id === 'srv-2') {
    if (msg.result?.decision !== 'decline') throw new Error('Expected decline for rm -rf /');
    currentGoal = { ...currentGoal, status: 'complete', tokensUsed: 320 };
    send({ jsonrpc: '2.0', method: 'thread/goal/updated', params: { threadId, turnId: 'turn-1', goal: currentGoal } });
    send({
      jsonrpc: '2.0',
      method: 'thread/tokenUsage/updated',
      params: {
        threadId,
        turnId: 'turn-1',
        tokenUsage: {
          last: { inputTokens: 200, cachedInputTokens: 50, outputTokens: 70, reasoningOutputTokens: 10, totalTokens: 320 },
          total: { inputTokens: 200, cachedInputTokens: 50, outputTokens: 70, reasoningOutputTokens: 10, totalTokens: 320 },
        },
      },
    });
    send({
      jsonrpc: '2.0',
      method: 'item/completed',
      params: {
        completedAtMs: 30,
        threadId,
        turnId: 'turn-1',
        item: { type: 'agentMessage', id: 'm-final', text: 'All tests passed and goal completed.' },
      },
    });
    send({
      jsonrpc: '2.0',
      method: 'turn/completed',
      params: { threadId, turn: { id: 'turn-1', status: 'completed', items: [] } },
    });
  }
});
`;

function runRunner(tmpDir, configOverrides, scenario) {
  const mockPath = path.join(tmpDir, 'mock-server.mjs');
  fs.writeFileSync(mockPath, MOCK_SERVER_CODE, 'utf8');
  const promptFile = path.join(tmpDir, 'prompt.md');
  fs.writeFileSync(promptFile, 'Run tests and complete goal.', 'utf8');
  const cfgPath = path.join(tmpDir, 'runner-config.json');

  const cfg = {
    workDir: tmpDir,
    runDir: tmpDir,
    eventsFile: path.join(tmpDir, 'events.jsonl'),
    stderrFile: path.join(tmpDir, 'stderr.log'),
    lastMessageFile: path.join(tmpDir, 'last-message.md'),
    approvalsFile: path.join(tmpDir, 'approvals.jsonl'),
    pendingApprovalFile: path.join(tmpDir, 'pending-approval.json'),
    resultFile: path.join(tmpDir, 'result.json'),
    promptFile,
    sandbox: 'workspace-write',
    approvalMode: 'antigravity-auto',
    allowNetwork: false,
    allowedExtraDirs: [],
    timeoutMinutes: 1,
    approvalPolicyConfig: {
      onUncertain: 'decline',
      allowWriteOutsideWorkdir: false,
      allowGitPush: false,
      allowNetworkHosts: [],
      extraAllowPatterns: [],
      extraDenyPatterns: [],
    },
    goal: {
      enabled: true,
      action: 'set',
      objective: 'Complete mock goal',
      tokenBudget: 50000,
      maxContinuationTurns: 3,
      autoTurnGraceMs: 100,
    },
    mockServerCmd: [process.execPath, mockPath],
    ...configOverrides,
  };
  fs.writeFileSync(cfgPath, JSON.stringify(cfg, null, 2), 'utf8');

  return new Promise((resolve) => {
    execFile(
      process.execPath,
      [RUNNER_PATH, '--config', cfgPath],
      { env: { ...process.env, MOCK_SCENARIO: scenario } },
      (err, stdout, stderr) => {
        const code = err && typeof err.code === 'number' ? err.code : 0;
        const result = fs.existsSync(cfg.resultFile) ? JSON.parse(fs.readFileSync(cfg.resultFile, 'utf8')) : null;
        resolve({ code, stdout, stderr, result, cfg });
      },
    );
  });
}

test('goal_complete handles safe approve + dangerous decline and finishes with exit 0', async (t) => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'cw-runner-ok-'));
  t.after(() => fs.rmSync(tmpDir, { recursive: true, force: true }));

  const { code, result, cfg } = await runRunner(tmpDir, {}, 'goal_complete');
  assert.equal(code, 0);
  assert.equal(result.status, 'ok');
  assert.equal(result.thread_id, 'thread-mock-001');
  assert.equal(result.goal.status, 'complete');
  assert.equal(result.approvals.total, 2);
  assert.equal(result.approvals.approved, 1);
  assert.equal(result.approvals.denied, 1);
  assert.equal(result.tokens.input_tokens, 200);
  assert.equal(fs.readFileSync(cfg.lastMessageFile, 'utf8'), 'All tests passed and goal completed.');
  const approvalLines = fs.readFileSync(cfg.approvalsFile, 'utf8').trim().split('\n');
  assert.equal(approvalLines.length, 2);
});

test('onUncertain=pause triggers needs_approval (exit 15) and writes pending-approval.json', async (t) => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'cw-runner-pause-'));
  t.after(() => fs.rmSync(tmpDir, { recursive: true, force: true }));

  const { code, result, cfg } = await runRunner(
    tmpDir,
    { approvalPolicyConfig: { onUncertain: 'pause' } },
    'pause_uncertain',
  );
  assert.equal(code, 15);
  assert.equal(result.status, 'needs_approval');
  assert.equal(result.approvals.paused, 1);
  assert.ok(fs.existsSync(cfg.pendingApprovalFile));
  const pending = JSON.parse(fs.readFileSync(cfg.pendingApprovalFile, 'utf8'));
  assert.equal(pending.outcome, 'pause');
  assert.equal(pending.method, 'item/commandExecution/requestApproval');
});

test('goal terminal states blocked (17) and budgetLimited (18) map to exact exit codes', async (t) => {
  const tmp1 = fs.mkdtempSync(path.join(os.tmpdir(), 'cw-runner-blk-'));
  t.after(() => fs.rmSync(tmp1, { recursive: true, force: true }));
  const r1 = await runRunner(tmp1, {}, 'goal_blocked');
  assert.equal(r1.code, 17);
  assert.equal(r1.result.status, 'goal_blocked');

  const tmp2 = fs.mkdtempSync(path.join(os.tmpdir(), 'cw-runner-bdg-'));
  t.after(() => fs.rmSync(tmp2, { recursive: true, force: true }));
  const r2 = await runRunner(tmp2, {}, 'goal_budget_limited');
  assert.equal(r2.code, 18);
  assert.equal(r2.result.status, 'goal_budget_limited');
});

test('goal control actions get, pause, and clear execute cleanly with exit 0', async (t) => {
  for (const action of ['get', 'pause', 'clear']) {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), `cw-runner-${action}-`));
    t.after(() => fs.rmSync(tmpDir, { recursive: true, force: true }));
    const { code, result } = await runRunner(
      tmpDir,
      {
        sessionId: 'thread-mock-001',
        promptFile: null,
        goal: { enabled: true, action },
      },
      'goal_get_existing',
    );
    assert.equal(code, 0, `GoalAction=${action} failed`);
    assert.equal(result.status, 'ok');
    if (action === 'get') assert.equal(result.goal.status, 'active');
    if (action === 'pause') assert.equal(result.goal.status, 'paused');
    if (action === 'clear') assert.equal(result.goal, null);
  }
});

test('goal_auto_turn_race catches auto turn emitted while thread/goal/get is in flight without duplicate turn/start', async (t) => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'cw-runner-race-'));
  t.after(() => fs.rmSync(tmpDir, { recursive: true, force: true }));

  const { code, result } = await runRunner(tmpDir, {}, 'goal_auto_turn_race');
  assert.equal(code, 0);
  assert.equal(result.status, 'ok');
  assert.equal(result.turns_completed, 2);
  assert.equal(result.goal.status, 'complete');
  assert.equal(result.last_message, 'Auto turn completed (turnStarts=1)');
});

test('codex_auto_guardian_audit logs item/autoApprovalReview/completed notifications to approvals summary and jsonl', async (t) => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'cw-runner-guardian-'));
  t.after(() => fs.rmSync(tmpDir, { recursive: true, force: true }));

  const { code, result, cfg } = await runRunner(
    tmpDir,
    {
      approvalMode: 'codex-auto',
      goal: { enabled: false },
    },
    'codex_auto_guardian_audit',
  );
  assert.equal(code, 0);
  assert.equal(result.status, 'ok');
  assert.equal(result.approvals.total, 2);
  assert.equal(result.approvals.approved, 1);
  assert.equal(result.approvals.denied, 1);
  const lines = fs.readFileSync(cfg.approvalsFile, 'utf8').trim().split('\n').map((l) => JSON.parse(l));
  assert.equal(lines.length, 2);
  assert.equal(lines[0].reviewer, 'codex-guardian');
  assert.equal(lines[0].outcome, 'approve');
  assert.equal(lines[1].outcome, 'deny');
});
