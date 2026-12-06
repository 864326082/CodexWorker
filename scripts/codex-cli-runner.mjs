import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';
import { evaluateApprovalRequest } from './approval-reviewer.mjs';

const EXIT_CODES = {
  ok: 0,
  goal_paused: 0,
  failed: 1,
  quota_exhausted: 10,
  auth: 11,
  transient: 12,
  timeout: 13,
  interrupted: 14,
  needs_approval: 15,
  approval_required: 16,
  goal_blocked: 17,
  goal_budget_limited: 18,
  goal_max_turns: 19,
};

function parseCliArgs(argv) {
  let configPath = null;
  for (let i = 2; i < argv.length; i++) {
    if (argv[i] === '--config' && i + 1 < argv.length) {
      configPath = argv[++i];
    }
  }
  if (!configPath) {
    throw new Error('Missing required --config <path> argument');
  }
  return JSON.parse(fs.readFileSync(configPath, 'utf8'));
}

function spawnAppServer(cfg) {
  if (Array.isArray(cfg.mockServerCmd) && cfg.mockServerCmd.length > 0) {
    return spawn(cfg.mockServerCmd[0], cfg.mockServerCmd.slice(1), {
      cwd: cfg.workDir,
      stdio: ['pipe', 'pipe', 'pipe'],
    });
  }

  const codexBin = String(cfg.codexBin || 'codex');
  const lower = codexBin.toLowerCase();
  if (lower.endsWith('.cmd')) {
    const siblingJs = path.join(path.dirname(codexBin), 'node_modules', '@openai', 'codex', 'bin', 'codex.js');
    if (fs.existsSync(siblingJs)) {
      return spawn(process.execPath, [siblingJs, 'app-server', '--stdio'], {
        cwd: cfg.workDir,
        stdio: ['pipe', 'pipe', 'pipe'],
      });
    }
    return spawn(process.env.ComSpec || 'cmd.exe', ['/d', '/s', '/c', `"${codexBin}" app-server --stdio`], {
      cwd: cfg.workDir,
      stdio: ['pipe', 'pipe', 'pipe'],
    });
  }

  return spawn(codexBin, ['app-server', '--stdio'], {
    cwd: cfg.workDir,
    stdio: ['pipe', 'pipe', 'pipe'],
  });
}

function killProcessTree(child) {
  if (!child || child.killed) return;
  try {
    child.stdin?.end();
  } catch {}
  if (process.platform === 'win32' && child.pid) {
    try {
      execFileSync('taskkill.exe', ['/PID', String(child.pid), '/T', '/F'], { stdio: 'ignore' });
      return;
    } catch {}
  }
  try {
    child.kill('SIGKILL');
  } catch {}
}

function classifyFailure(errObj, errList) {
  const code = typeof errObj?.codexErrorInfo === 'string'
    ? errObj.codexErrorInfo
    : errObj?.codexErrorInfo && typeof errObj.codexErrorInfo === 'object'
      ? Object.keys(errObj.codexErrorInfo)[0] || ''
      : '';
  const combined = [code, errObj?.message || '', ...(errList || [])].join('\n');

  if (
    /usageLimitExceeded|rateLimitExceeded|sessionBudgetExceeded|apiKeySpendLimitExceeded|projectSpendLimitExceeded|organizationSpendLimitExceeded/i.test(code) ||
    /usage limit|rate.?limit|quota|\b429\b|too many requests|purchase more credits|try again (?:in|at)/i.test(combined)
  ) {
    return 'quota_exhausted';
  }
  if (
    /unauthorized/i.test(code) ||
    /\b401\b|unauthori[sz]ed|not logged in|codex login|authenticat|token (?:has )?expired|refresh token/i.test(combined)
  ) {
    return 'auth';
  }
  if (
    /serverOverloaded|internalServerError|responseStreamDisconnected|responseTooManyFailedAttempts/i.test(code) ||
    /stream (?:disconnected|error|closed)|connection (?:reset|refused|closed|error)|network|timed? ?out|econnreset|\b50[0234]\b|overloaded|server error|reconnect/i.test(combined)
  ) {
    return 'transient';
  }
  return 'failed';
}

function buildSandboxPolicy(sandbox, allowNetwork, workDir, allowedExtraDirs) {
  if (sandbox === 'danger-full-access') {
    return { type: 'dangerFullAccess' };
  }
  if (sandbox === 'read-only') {
    return { type: 'readOnly', networkAccess: Boolean(allowNetwork) };
  }
  const roots = [workDir, ...(Array.isArray(allowedExtraDirs) ? allowedExtraDirs.filter(Boolean) : [])];
  return {
    type: 'workspaceWrite',
    writableRoots: roots,
    networkAccess: Boolean(allowNetwork),
  };
}

function writeJsonSafe(filePath, data) {
  if (!filePath) return;
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  fs.writeFileSync(filePath, JSON.stringify(data, null, 2), 'utf8');
}

function formatChangeKind(kind) {
  if (typeof kind === 'string') return kind;
  if (kind && typeof kind === 'object' && typeof kind.type === 'string') return kind.type;
  return 'change';
}

function closeStream(stream) {
  if (!stream) return Promise.resolve();
  return new Promise((resolve) => {
    if (stream.writableEnded || stream.closed) {
      resolve();
      return;
    }
    stream.once('finish', resolve);
    stream.once('close', resolve);
    stream.once('error', resolve);
    stream.end();
  });
}

async function run() {
  const cfg = parseCliArgs(process.argv);
  const eventsStream = cfg.eventsFile ? fs.createWriteStream(cfg.eventsFile, { flags: 'a', encoding: 'utf8' }) : null;
  const stderrStream = cfg.stderrFile ? fs.createWriteStream(cfg.stderrFile, { flags: 'a', encoding: 'utf8' }) : null;
  if (cfg.approvalsFile) {
    fs.mkdirSync(path.dirname(cfg.approvalsFile), { recursive: true });
  }

  const child = spawnAppServer(cfg);
  if (stderrStream && child.stderr) {
    child.stderr.pipe(stderrStream);
  }

  let nextId = 1;
  const pending = new Map();
  let threadId = cfg.sessionId || null;
  let activeTurnId = null;
  let latestGoal = null;
  let latestTokenUsage = null;
  let latestPlanTodo = null;
  let pausedForApproval = false;
  let pendingApprovalPayload = null;
  let timedOut = false;

  const messages = [];
  const files = new Set();
  const errors = [];
  const approvalStats = {
    total: 0,
    approved: 0,
    partial_approved: 0,
    denied: 0,
    paused: 0,
    items: [],
  };

  let turnStartedWaiters = [];
  let turnCompletedWaiters = [];
  let unseenTurnStarted = false;
  const completedTurnsQueue = [];

  const waitForNextTurnStarted = (ms) => {
    if (unseenTurnStarted || activeTurnId !== null || completedTurnsQueue.length > 0) {
      unseenTurnStarted = false;
      return Promise.resolve(true);
    }
    return new Promise((resolve) => {
      const timer = setTimeout(() => {
        turnStartedWaiters = turnStartedWaiters.filter((fn) => fn !== onStart);
        resolve(false);
      }, ms);
      const onStart = () => {
        clearTimeout(timer);
        unseenTurnStarted = false;
        resolve(true);
      };
      turnStartedWaiters.push(onStart);
    });
  };

  const waitForTurnCompleted = () => {
    if (completedTurnsQueue.length > 0) {
      return Promise.resolve(completedTurnsQueue.shift());
    }
    return new Promise((resolve, reject) => {
      turnCompletedWaiters.push({ resolve, reject });
    });
  };

  const rejectAllWaiters = (err) => {
    for (const [, p] of pending) p.reject(err);
    pending.clear();
    for (const w of turnCompletedWaiters) w.reject(err);
    turnCompletedWaiters = [];
  };

  const sendRaw = (obj) => {
    if (!child.stdin.writable) return;
    child.stdin.write(JSON.stringify(obj) + '\n');
  };

  const request = (method, params) => new Promise((resolve, reject) => {
    const id = nextId++;
    pending.set(id, { resolve, reject, method });
    sendRaw({ jsonrpc: '2.0', id, method, params });
  });

  const notify = (method, params) => {
    sendRaw(params === undefined ? { jsonrpc: '2.0', method } : { jsonrpc: '2.0', method, params });
  };

  const policy = {
    workDir: cfg.workDir,
    allowedExtraDirs: Array.isArray(cfg.allowedExtraDirs) ? cfg.allowedExtraDirs : [],
    sandbox: cfg.approvalMode === 'none' ? 'danger-full-access' : (cfg.sandbox || 'workspace-write'),
    allowNetwork: Boolean(cfg.allowNetwork),
    onUncertain: cfg.approvalPolicyConfig?.onUncertain || 'decline',
    allowWriteOutsideWorkdir: Boolean(cfg.approvalPolicyConfig?.allowWriteOutsideWorkdir),
    allowGitPush: Boolean(cfg.approvalPolicyConfig?.allowGitPush),
    allowNetworkHosts: cfg.approvalPolicyConfig?.allowNetworkHosts || [],
    extraAllowPatterns: cfg.approvalPolicyConfig?.extraAllowPatterns || [],
    extraDenyPatterns: cfg.approvalPolicyConfig?.extraDenyPatterns || [],
  };

  const handleServerRequest = (msg) => {
    const ev = evaluateApprovalRequest(msg.method, msg.params || {}, policy);
    const record = {
      timestamp: new Date().toISOString(),
      method: msg.method,
      outcome: ev.outcome,
      riskLevel: ev.riskLevel,
      reason: ev.reason,
      summary: ev.summary,
      requestParams: msg.params || {},
      response: ev.response,
    };

    approvalStats.total++;
    if (ev.outcome === 'approve') approvalStats.approved++;
    else if (ev.outcome === 'partial_approve') approvalStats.partial_approved++;
    else if (ev.outcome === 'pause') approvalStats.paused++;
    else approvalStats.denied++;

    if (approvalStats.items.length < 30) {
      approvalStats.items.push({
        method: msg.method,
        outcome: ev.outcome,
        riskLevel: ev.riskLevel,
        summary: ev.summary,
        reason: ev.reason,
      });
    }

    if (cfg.approvalsFile) {
      fs.appendFileSync(cfg.approvalsFile, JSON.stringify(record) + '\n', 'utf8');
    }

    if (ev.response !== null) {
      sendRaw({ jsonrpc: '2.0', id: msg.id, result: ev.response });
    } else {
      sendRaw({ jsonrpc: '2.0', id: msg.id, error: { code: -32601, message: ev.reason } });
    }

    if (ev.outcome === 'pause') {
      pausedForApproval = true;
      pendingApprovalPayload = record;
      writeJsonSafe(cfg.pendingApprovalFile, record);
      const tid = msg.params?.threadId || threadId;
      const turnId = msg.params?.turnId || activeTurnId;
      if (tid && turnId) {
        request('turn/interrupt', { threadId: tid, turnId }).catch(() => {});
      }
    }
  };

  const handleNotification = (msg) => {
    const method = msg.method;
    const params = msg.params || {};
    switch (method) {
      case 'turn/started': {
        activeTurnId = params.turn?.id || activeTurnId || 'active';
        if (turnStartedWaiters.length > 0) {
          const waiters = turnStartedWaiters.splice(0);
          for (const w of waiters) w(true);
        } else {
          unseenTurnStarted = true;
        }
        break;
      }
      case 'turn/completed': {
        activeTurnId = null;
        unseenTurnStarted = false;
        const turnPayload = params.turn || { status: 'completed', items: [] };
        if (turnCompletedWaiters.length > 0) {
          const waiters = turnCompletedWaiters.splice(0);
          for (const w of waiters) w.resolve(turnPayload);
        } else {
          completedTurnsQueue.push(turnPayload);
        }
        break;
      }
      case 'item/completed': {
        const it = params.item;
        if (!it) break;
        if (it.type === 'agentMessage' && typeof it.text === 'string') {
          messages.push(it.text);
        } else if (it.type === 'fileChange' && Array.isArray(it.changes)) {
          for (const c of it.changes) {
            files.add(`${formatChangeKind(c.kind)} ${c.path}`);
          }
        }
        break;
      }
      case 'turn/plan/updated': {
        if (Array.isArray(params.plan)) {
          latestPlanTodo = params.plan.map((p) => ({
            text: p.step || p.text || '',
            completed: p.status === 'completed',
          }));
        }
        break;
      }
      case 'thread/tokenUsage/updated': {
        if (params.tokenUsage) {
          latestTokenUsage = params.tokenUsage;
        }
        break;
      }
      case 'thread/goal/updated': {
        if (params.goal) {
          latestGoal = params.goal;
        }
        break;
      }
      case 'thread/goal/cleared': {
        latestGoal = null;
        break;
      }
      case 'item/autoApprovalReview/completed': {
        const review = params.review || {};
        const action = params.action || {};
        const reviewStatus = review.status || 'unknown';
        const outcome = reviewStatus === 'approved' ? 'approve' : 'deny';
        const riskLevel = review.riskLevel || 'medium';
        const reason = review.rationale || `Codex Guardian: ${reviewStatus}`;
        const summary = action.command
          ? `guardian command: ${String(action.command).slice(0, 120)}`
          : action.server
            ? `guardian mcp: ${action.server}/${action.toolName || ''}`
            : `guardian ${action.type || 'action'}`;

        approvalStats.total++;
        if (outcome === 'approve') approvalStats.approved++;
        else approvalStats.denied++;

        if (approvalStats.items.length < 30) {
          approvalStats.items.push({
            method: 'item/autoApprovalReview/completed',
            outcome,
            riskLevel,
            summary,
            reason,
          });
        }

        if (cfg.approvalsFile) {
          const record = {
            timestamp: new Date().toISOString(),
            method: 'item/autoApprovalReview/completed',
            reviewer: 'codex-guardian',
            decisionSource: params.decisionSource || null,
            reviewId: params.reviewId || null,
            outcome,
            riskLevel,
            reason,
            summary,
            action,
            review,
          };
          fs.appendFileSync(cfg.approvalsFile, JSON.stringify(record) + '\n', 'utf8');
        }
        break;
      }
      case 'error': {
        if (!params.willRetry && params.error?.message) {
          errors.push(String(params.error.message));
        }
        break;
      }
      default:
        break;
    }
  };

  const rl = readline.createInterface({ input: child.stdout, crlfDelay: Infinity });
  rl.on('line', (line) => {
    if (!line.trim()) return;
    if (eventsStream) eventsStream.write(line + '\n');
    let msg;
    try {
      msg = JSON.parse(line);
    } catch {
      return;
    }
    if (msg.id !== undefined && msg.method !== undefined) {
      handleServerRequest(msg);
    } else if (msg.id !== undefined) {
      const waiter = pending.get(msg.id);
      if (waiter) {
        pending.delete(msg.id);
        if (msg.error) waiter.reject(msg.error);
        else waiter.resolve(msg.result);
      }
    } else if (msg.method) {
      handleNotification(msg);
    }
  });

  child.on('exit', (code, signal) => {
    rejectAllWaiters(new Error(`app-server exited unexpectedly (code=${code}, signal=${signal})`));
  });

  const timeoutMs = Math.max(1000, Number(cfg.timeoutMinutes || 90) * 60 * 1000);
  const watchdog = setTimeout(() => {
    timedOut = true;
    errors.push(`Execution timed out after ${cfg.timeoutMinutes} minutes`);
    killProcessTree(child);
    rejectAllWaiters(new Error('timeout'));
  }, timeoutMs);

  let status = 'failed';
  let turnsCompleted = 0;

  try {
    await request('initialize', {
      clientInfo: { name: 'codex-worker', title: 'CodexWorker (Antigravity)', version: '1.1.0' },
      capabilities: { experimentalApi: true },
    });
    notify('initialized');

    const goalCfg = cfg.goal || {};
    const goalAction = goalCfg.action || null;

    if (goalAction && ['get', 'pause', 'clear'].includes(goalAction)) {
      if (!threadId) {
        throw new Error(`SessionId is required for GoalAction=${goalAction}`);
      }
      await request('thread/resume', {
        threadId,
        cwd: cfg.workDir,
        excludeTurns: true,
      });

      if (goalAction === 'get') {
        const res = await request('thread/goal/get', { threadId });
        latestGoal = res?.goal || null;
      } else if (goalAction === 'pause') {
        const res = await request('thread/goal/set', {
          threadId,
          status: 'paused',
          origin: 'user',
        });
        latestGoal = res?.goal || null;
      } else if (goalAction === 'clear') {
        await request('thread/goal/clear', { threadId, origin: 'user' });
        latestGoal = null;
      }
      status = 'ok';
    } else {
      const approvalMode = cfg.approvalMode || 'antigravity-auto';
      const effectiveSandbox = approvalMode === 'none' ? 'danger-full-access' : (cfg.sandbox || 'workspace-write');
      const approvalPolicy = approvalMode === 'none' ? 'never' : 'on-request';
      const approvalsReviewer = approvalMode === 'antigravity-auto'
        ? 'user'
        : approvalMode === 'codex-auto'
          ? 'auto_review'
          : null;

      const threadConfig = {};
      if (cfg.effort) threadConfig.model_reasoning_effort = cfg.effort;
      if (goalCfg.enabled) threadConfig.features = { goals: true };
      if (cfg.allowNetwork) threadConfig.sandbox_workspace_write = { network_access: true };

      const commonThreadParams = {
        cwd: cfg.workDir,
        approvalPolicy,
        sandbox: effectiveSandbox,
        ...(approvalsReviewer ? { approvalsReviewer } : {}),
        ...(cfg.model ? { model: cfg.model } : {}),
        ...(Object.keys(threadConfig).length > 0 ? { config: threadConfig } : {}),
      };

      if (threadId) {
        await request('thread/resume', {
          ...commonThreadParams,
          threadId,
          excludeTurns: true,
        });
      } else {
        const started = await request('thread/start', {
          ...commonThreadParams,
          ephemeral: false,
        });
        threadId = started?.thread?.id || null;
      }

      if (!threadId) {
        throw new Error('Failed to obtain threadId from app-server');
      }

      if (goalCfg.enabled) {
        const setParams = {
          threadId,
          status: 'active',
          origin: 'user',
          ...(goalCfg.objective ? { objective: String(goalCfg.objective) } : {}),
          ...(goalCfg.tokenBudget ? { tokenBudget: Number(goalCfg.tokenBudget) } : {}),
        };
        const gRes = await request('thread/goal/set', setParams);
        if (gRes?.goal) latestGoal = gRes.goal;
      }

      let promptText = '';
      if (cfg.promptFile && fs.existsSync(cfg.promptFile)) {
        promptText = fs.readFileSync(cfg.promptFile, 'utf8');
      } else if (goalCfg.objective) {
        promptText = String(goalCfg.objective);
      } else {
        throw new Error('Either promptFile or goal.objective must be provided');
      }

      const sandboxPolicy = buildSandboxPolicy(
        effectiveSandbox,
        cfg.allowNetwork,
        cfg.workDir,
        cfg.allowedExtraDirs,
      );

      const startTurnWithPrompt = async (text) => {
        unseenTurnStarted = false;
        const startRes = await request('turn/start', {
          threadId,
          input: [{ type: 'text', text, text_elements: [] }],
          cwd: cfg.workDir,
          approvalPolicy,
          sandboxPolicy,
          ...(approvalsReviewer ? { approvalsReviewer } : {}),
          ...(cfg.model ? { model: cfg.model } : {}),
          ...(cfg.effort ? { effort: cfg.effort } : {}),
        });
        if (startRes?.turn?.id && !activeTurnId && completedTurnsQueue.length === 0) {
          activeTurnId = startRes.turn.id;
        }
        return waitForTurnCompleted();
      };

      const maxGoalTurns = Math.max(1, Number(goalCfg.maxContinuationTurns || 8));
      const autoTurnGraceMs = Math.max(100, Number(goalCfg.autoTurnGraceMs ?? 3000));

      let currentTurnPromise = startTurnWithPrompt(promptText);
      while (true) {
        const turn = await currentTurnPromise;
        turnsCompleted++;

        // Collect assistant message from turn.items if item/completed wasn't emitted
        if (Array.isArray(turn?.items)) {
          for (const it of turn.items) {
            if (it.type === 'agentMessage' && it.text && !messages.includes(it.text)) {
              messages.push(it.text);
            } else if (it.type === 'fileChange' && Array.isArray(it.changes)) {
              for (const c of it.changes) files.add(`${formatChangeKind(c.kind)} ${c.path}`);
            }
          }
        }

        if (pausedForApproval) {
          status = 'needs_approval';
          break;
        }
        if (turn?.status === 'failed') {
          if (turn.error?.message) errors.push(String(turn.error.message));
          status = classifyFailure(turn.error, errors);
          break;
        }
        if (turn?.status === 'interrupted') {
          status = 'interrupted';
          break;
        }

        if (!goalCfg.enabled) {
          status = 'ok';
          break;
        }

        try {
          const g = await request('thread/goal/get', { threadId });
          if (g && 'goal' in g) latestGoal = g.goal;
        } catch {}

        const gStatus = latestGoal?.status;
        if (!latestGoal || gStatus === 'complete') {
          status = 'ok';
          break;
        }
        if (gStatus === 'usageLimited') {
          status = 'quota_exhausted';
          break;
        }
        if (gStatus === 'blocked') {
          status = 'goal_blocked';
          break;
        }
        if (gStatus === 'budgetLimited') {
          status = 'goal_budget_limited';
          break;
        }
        if (gStatus === 'paused') {
          status = 'goal_paused';
          break;
        }

        if (turnsCompleted >= maxGoalTurns) {
          status = 'goal_max_turns';
          break;
        }

        const autoStarted = await waitForNextTurnStarted(autoTurnGraceMs);
        if (autoStarted) {
          currentTurnPromise = waitForTurnCompleted();
        } else {
          currentTurnPromise = startTurnWithPrompt(
            'The goal is still active. Check current progress against the goal objective and completion criteria, finish any remaining work and verification, then mark the goal complete (or blocked with concrete reasons).',
          );
        }
      }
    }
  } catch (err) {
    if (timedOut) {
      status = 'timeout';
    } else if (pausedForApproval) {
      status = 'needs_approval';
    } else {
      const msg = err?.message || String(err);
      errors.push(msg);
      status = classifyFailure(err, errors);
    }
  } finally {
    clearTimeout(watchdog);
    killProcessTree(child);
    await Promise.all([closeStream(eventsStream), closeStream(stderrStream)]);
  }

  const lastMessage = messages.length > 0 ? messages[messages.length - 1] : '';
  if (cfg.lastMessageFile) {
    fs.mkdirSync(path.dirname(cfg.lastMessageFile), { recursive: true });
    fs.writeFileSync(cfg.lastMessageFile, lastMessage, 'utf8');
  }

  const totalTok = latestTokenUsage?.total || null;
  const resultPayload = {
    status,
    thread_id: threadId,
    turns_completed: turnsCompleted,
    last_message: lastMessage,
    errors: [...new Set(errors.filter(Boolean))],
    files: [...files],
    todo: latestPlanTodo,
    tokens: totalTok
      ? {
          input_tokens: Number(totalTok.inputTokens || 0),
          cached_input_tokens: Number(totalTok.cachedInputTokens || 0),
          output_tokens: Number(totalTok.outputTokens || 0),
        }
      : null,
    goal: latestGoal,
    approvals: approvalStats,
    pending_approval: pendingApprovalPayload,
  };

  writeJsonSafe(cfg.resultFile, resultPayload);
  process.exit(EXIT_CODES[status] ?? 1);
}

run().catch((err) => {
  console.error(err?.stack || String(err));
  process.exit(1);
});
