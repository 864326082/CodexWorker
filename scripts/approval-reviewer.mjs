import os from 'node:os';
import path from 'node:path';

const IS_WIN = process.platform === 'win32';

const HARD_DENY_PATTERNS = [
  {
    name: 'destructive-rm',
    regex: /\brm\s+-[a-z]*r[a-z]*f[a-z]*\s+(?:\/|~|\$HOME|[A-Za-z]:\\?\s*$)/i,
    risk: 'critical',
    reason: 'Blocked destructive recursive force-delete on root/home/drive path',
  },
  {
    name: 'destructive-win-del',
    regex: /\bdel\s+\/[sqf]+.*(?:[A-Za-z]:\\Windows|[A-Za-z]:\\$|\*)/i,
    risk: 'critical',
    reason: 'Blocked destructive recursive delete command',
  },
  {
    name: 'destructive-win-rd',
    regex: /\brd\s+\/s\s+\/q\s+[A-Za-z]:\\(?:$|Windows|Users)/i,
    risk: 'critical',
    reason: 'Blocked destructive directory removal on system/drive root',
  },
  {
    name: 'disk-or-boot-admin',
    regex: /\b(?:format-volume|diskpart|bcdedit|mkfs\.[a-z0-9]+)\b/i,
    risk: 'critical',
    reason: 'Blocked disk formatting or boot configuration command',
  },
  {
    name: 'registry-hklm-delete',
    regex: /\breg\s+delete\s+hklm\b/i,
    risk: 'critical',
    reason: 'Blocked HKLM registry deletion',
  },
  {
    name: 'power-control',
    regex: /\b(?:shutdown|reboot|restart-computer|stop-computer)\b/i,
    risk: 'critical',
    reason: 'Blocked system shutdown/reboot command',
  },
  {
    name: 'raw-disk-dd',
    regex: /\bdd\s+.*\bof=\/dev\//i,
    risk: 'critical',
    reason: 'Blocked raw device write via dd',
  },
  {
    name: 'remote-pipe-to-shell',
    regex: /\b(?:curl|wget|irm|invoke-webrequest|iwr)\b[^|]*\|\s*(?:sh|bash|zsh|pwsh|powershell|iex|invoke-expression)\b/i,
    risk: 'critical',
    reason: 'Blocked remote script piped directly into shell/interpreter',
  },
  {
    name: 'git-force-push',
    regex: /\bgit\s+push\b.*(?:--force(?:-with-lease)?|\s-f\b)/i,
    risk: 'high',
    reason: 'Blocked destructive git force push',
  },
  {
    name: 'git-reset-hard',
    regex: /\bgit\s+reset\s+--hard\b/i,
    risk: 'high',
    reason: 'Blocked destructive git reset --hard',
  },
  {
    name: 'git-clean-fdx',
    regex: /\bgit\s+clean\s+-[a-z]*f[a-z]*x\b/i,
    risk: 'high',
    reason: 'Blocked destructive git clean -fdx',
  },
];

const SECRET_PATH_REGEX = /(?:^|[\/\\])\.(?:ssh|aws)(?:[\/\\]|$)|\.codex[\/\\]auth\.json|\bid_(?:rsa|ed25519)\b/i;

const METADATA_HOST_REGEX = /^(?:169\.254\.\d+\.\d+|metadata\.google\.internal)$/i;

const READ_ONLY_MUTATING_REGEX =
  /(?:^|\s)(?:>{1,2}|set-content|add-content|out-file|remove-item|new-item|copy-item|move-item|rm|mv|cp|mkdir|rmdir|del|rd|touch|chmod|chown|npm\s+(?:install|i|ci|uninstall|update)|pnpm\s+(?:install|add|remove)|yarn\s+(?:install|add|remove)|pip\s+(?:install|uninstall)|cargo\s+install|git\s+(?:commit|add|checkout|switch|merge|rebase|cherry-pick|reset|stash|apply|am|push|pull))\b/i;

const OUT_OF_WORKSPACE_SYS_PATH_REGEX = /(?:[A-Za-z]:\\(?:Windows|Program Files(?: \(x86\))?|ProgramData|Users\\[^\\]+\\\.(?:ssh|aws|codex))|\/(?:etc|usr|bin|sbin|var|root|boot)\b|\.\.[\/\\]\.\.)/i;

const SAFE_TOOL_PREFIXES = new Set([
  'npm', 'npx', 'pnpm', 'yarn', 'node', 'bun', 'deno',
  'python', 'python3', 'py', 'pytest', 'pip', 'uv', 'poetry',
  'cargo', 'rustc', 'go', 'dotnet', 'msbuild', 'mvn', 'gradle', 'java', 'javac',
  'cmake', 'make', 'ninja', 'tsc', 'tsx', 'vitest', 'jest', 'mocha',
  'eslint', 'prettier', 'ruff', 'mypy', 'flake8', 'black',
  'pwsh', 'powershell',
  'rg', 'fd', 'findstr', 'where', 'which', 'echo', 'dir', 'ls', 'cat', 'type',
  'head', 'tail', 'wc', 'sort', 'pwd', 'cd',
  'get-childitem', 'get-content', 'select-string', 'test-path',
  'mkdir', 'new-item', 'copy-item', 'move-item',
]);

const SAFE_GIT_SUBCOMMANDS = new Set([
  'status', 'diff', 'log', 'show', 'branch', 'rev-parse', 'ls-files',
  'check-ignore', 'stash', 'add', 'rev-list', 'describe', 'grep', 'blame',
]);

function normalizePathForCompare(p) {
  const resolved = path.resolve(String(p));
  return IS_WIN ? resolved.toLowerCase() : resolved;
}

/**
 * Checks whether targetPath equals or sits beneath any directory in allowedRoots.
 */
export function isPathWithin(targetPath, allowedRoots) {
  if (!targetPath || !Array.isArray(allowedRoots) || allowedRoots.length === 0) {
    return false;
  }
  const target = normalizePathForCompare(targetPath);
  for (const root of allowedRoots) {
    if (!root) continue;
    const base = normalizePathForCompare(root);
    if (target === base) return true;
    const prefix = base.endsWith(path.sep) ? base : base + path.sep;
    if (target.startsWith(prefix)) return true;
  }
  return false;
}

function compilePatternList(patterns) {
  if (!Array.isArray(patterns)) return [];
  const compiled = [];
  for (const pat of patterns) {
    if (!pat) continue;
    if (pat instanceof RegExp) {
      compiled.push(pat);
    } else {
      try {
        compiled.push(new RegExp(String(pat), 'i'));
      } catch {
        // Ignore invalid user regex rather than crashing the approval loop.
      }
    }
  }
  return compiled;
}

function hostMatchesAllowlist(host, allowList) {
  if (!host || !Array.isArray(allowList) || allowList.length === 0) return false;
  const h = host.toLowerCase();
  for (const entry of allowList) {
    if (!entry) continue;
    const e = String(entry).trim().toLowerCase();
    if (!e) continue;
    if (e.startsWith('*.')) {
      const suffix = e.slice(1); // '.example.com'
      if (h.endsWith(suffix) && h.length > suffix.length) return true;
    } else if (h === e) {
      return true;
    }
  }
  return false;
}

function getAllowedRoots(policy) {
  const roots = [];
  if (policy?.workDir) roots.push(policy.workDir);
  if (Array.isArray(policy?.allowedExtraDirs)) {
    for (const d of policy.allowedExtraDirs) {
      if (d) roots.push(d);
    }
  }
  return roots;
}

function makeUncertainResult(policy, riskLevel, reason, summary, responseMap) {
  const isPause = policy?.onUncertain === 'pause';
  return {
    outcome: isPause ? 'pause' : 'deny',
    riskLevel,
    reason,
    summary,
    response: isPause ? responseMap.pause : responseMap.deny,
  };
}

function stripLeadingEnvAssignments(segment) {
  let s = segment.trim();
  // Strip common Unix/PS env assignments or leading `& ` invocation operator
  s = s.replace(/^&\s+/, '');
  while (/^[A-Za-z_][A-Za-z0-9_]*=(?:"[^"]*"|'[^']*'|\S+)\s+/.test(s)) {
    s = s.replace(/^[A-Za-z_][A-Za-z0-9_]*=(?:"[^"]*"|'[^']*'|\S+)\s+/, '');
  }
  return s.trim();
}

function hasDisallowedCommandPaths(command, allowedRootsWithTmp) {
  if (/(?:^|[\s"'=/\\])\.\.(?:[\/\\]|$)/.test(command)) {
    return true;
  }

  const winPaths = command.match(/[A-Za-z]:[\/\\][^\s"'|&;<>]+/g) || [];
  for (const p of winPaths) {
    if (SECRET_PATH_REGEX.test(p) || !isPathWithin(p, allowedRootsWithTmp)) {
      return true;
    }
  }

  const unixRegex = /(?:^|[\s=])(\/(?:etc|usr|bin|sbin|var|root|boot|home|opt|tmp|mnt|Volumes|Users|private)(?:\/[^\s"'|&;<>]*)?)/g;
  let m;
  while ((m = unixRegex.exec(command)) !== null) {
    const p = m[1];
    if (SECRET_PATH_REGEX.test(p) || !isPathWithin(p, allowedRootsWithTmp)) {
      return true;
    }
  }
  return false;
}

function isSafeWorkspaceCommand(command, policy, allowedRootsWithTmp, cwd) {
  if (!command || typeof command !== 'string') return false;
  if (OUT_OF_WORKSPACE_SYS_PATH_REGEX.test(command)) return false;
  if (/\$\(|`|<\(|>\(/.test(command)) return false;
  if (hasDisallowedCommandPaths(command, allowedRootsWithTmp)) return false;

  // Split chained commands and pipelines so every stage is validated individually
  const segments = command.split(/\s*(?:&&|\|\||;|\|)\s*/).map((s) => s.trim()).filter(Boolean);
  if (segments.length === 0) return false;

  for (const rawSeg of segments) {
    // Allow simple cd to workdir/allowed dir before another command
    const seg = stripLeadingEnvAssignments(rawSeg);
    if (!seg) continue;

    // Extract first token (strip surrounding quotes)
    const match = seg.match(/^(?:"([^"]+)"|'([^']+)'|([^\s|><]+))(?:\s+(.*))?$/);
    if (!match) return false;
    const rawToken = match[1] || match[2] || match[3] || '';
    const rest = (match[4] || '').trim();
    const baseToken = path.basename(rawToken).replace(/\.(?:exe|cmd|bat|ps1)$/i, '').toLowerCase();

    if (baseToken === 'git') {
      // Check optional -C <dir> before git subcommand
      let gitRest = rest;
      const cFlag = gitRest.match(/^-C\s+(?:"([^"]+)"|'([^']+)'|(\S+))\s*(.*)$/i);
      if (cFlag) {
        const gitDir = cFlag[1] || cFlag[2] || cFlag[3];
        if (!isPathWithin(gitDir, allowedRootsWithTmp)) return false;
        gitRest = (cFlag[4] || '').trim();
      }
      const sub = (gitRest.split(/\s+/)[0] || '').toLowerCase();
      if (!SAFE_GIT_SUBCOMMANDS.has(sub)) return false;
      continue;
    }

    if (baseToken === 'pwsh' || baseToken === 'powershell') {
      if (/(?:^|\s)-(?:c|command|e|ec|enc|encodedcommand)(?:\s|$)/i.test(rest)) {
        return false;
      }
      const fileMatch = rest.match(/(?:^|\s)-file\s+(?:"([^"]+)"|'([^']+)'|(\S+))/i);
      if (!fileMatch) return false;
      const scriptArg = fileMatch[1] || fileMatch[2] || fileMatch[3];
      const baseCwd = cwd || policy?.workDir || process.cwd();
      const resolvedScript = path.resolve(baseCwd, scriptArg);
      if (SECRET_PATH_REGEX.test(resolvedScript) || !isPathWithin(resolvedScript, allowedRootsWithTmp)) {
        return false;
      }
      continue;
    }

    if (baseToken === 'node' || baseToken === 'bun' || baseToken === 'deno') {
      if (/(?:^|\s)(?:-e|--eval|-p|--print|eval)(?:\s|$)/i.test(rest)) {
        return false;
      }
      continue;
    }

    if (baseToken === 'python' || baseToken === 'python3' || baseToken === 'py') {
      if (/(?:^|\s)-c(?:\s|$)/i.test(rest)) {
        return false;
      }
      continue;
    }

    if (!SAFE_TOOL_PREFIXES.has(baseToken)) {
      return false;
    }
  }
  return true;
}

function evaluateCommandExecution(params, policy) {
  const command = String(params?.command || '').trim();
  const cwd = params?.cwd ? String(params.cwd) : null;
  const summary = command ? `command: ${command.slice(0, 140)}` : `command item ${params?.itemId || ''}`;
  const allowedRoots = getAllowedRoots(policy);
  const allowedRootsWithTmp = [...allowedRoots, os.tmpdir()];

  if (params?.kind === 'humanCommand') {
    return makeUncertainResult(
      policy,
      'high',
      'humanCommand checkpoints require explicit human authorization',
      summary,
      { pause: { decision: 'cancel' }, deny: { decision: 'decline' } },
    );
  }

  if (params?.networkApprovalContext) {
    const host = String(params.networkApprovalContext.host || '').trim();
    if (METADATA_HOST_REGEX.test(host)) {
      return {
        outcome: 'deny',
        riskLevel: 'critical',
        reason: `Blocked network access to link-local/metadata host: ${host}`,
        summary: `${summary} [host=${host}]`,
        response: { decision: 'decline' },
      };
    }
    if (policy?.allowNetwork || hostMatchesAllowlist(host, policy?.allowNetworkHosts)) {
      return {
        outcome: 'approve',
        riskLevel: 'low',
        reason: `Network access approved for host ${host}`,
        summary: `${summary} [host=${host}]`,
        response: { decision: 'accept' },
      };
    }
    return makeUncertainResult(
      policy,
      'high',
      `Network access requested for unapproved host: ${host}`,
      `${summary} [host=${host}]`,
      { pause: { decision: 'cancel' }, deny: { decision: 'decline' } },
    );
  }

  for (const rule of HARD_DENY_PATTERNS) {
    if (rule.regex.test(command)) {
      return {
        outcome: 'deny',
        riskLevel: rule.risk,
        reason: rule.reason,
        summary,
        response: { decision: 'decline' },
      };
    }
  }

  if (/\bgit\s+push(?:\s|$)/i.test(command) && !policy?.allowGitPush) {
    return {
      outcome: 'deny',
      riskLevel: 'high',
      reason: 'Blocked git push (allow_git_push is false)',
      summary,
      response: { decision: 'decline' },
    };
  }

  if (SECRET_PATH_REGEX.test(command)) {
    return {
      outcome: 'deny',
      riskLevel: 'critical',
      reason: 'Blocked command referencing sensitive credential/secret paths',
      summary,
      response: { decision: 'decline' },
    };
  }

  for (const rx of compilePatternList(policy?.extraDenyPatterns)) {
    if (rx.test(command)) {
      return {
        outcome: 'deny',
        riskLevel: 'high',
        reason: `Blocked by extra_deny_patterns (${rx.source})`,
        summary,
        response: { decision: 'decline' },
      };
    }
  }

  if (policy?.sandbox === 'read-only' && READ_ONLY_MUTATING_REGEX.test(command)) {
    return {
      outcome: 'deny',
      riskLevel: 'high',
      reason: 'Blocked mutating command under read-only sandbox policy',
      summary,
      response: { decision: 'decline' },
    };
  }

  const cwdAllowed = !cwd || isPathWithin(cwd, allowedRootsWithTmp);

  if (cwdAllowed) {
    for (const rx of compilePatternList(policy?.extraAllowPatterns)) {
      if (rx.test(command)) {
        return {
          outcome: 'approve',
          riskLevel: 'low',
          reason: `Approved by extra_allow_patterns (${rx.source})`,
          summary,
          response: { decision: 'accept' },
        };
      }
    }

    const actions = Array.isArray(params?.commandActions) ? params.commandActions : [];
    if (actions.length > 0) {
      const allSafeRead = actions.every((a) => {
        if (!a || !['read', 'listFiles', 'search'].includes(a.type)) return false;
        if (a.path && (SECRET_PATH_REGEX.test(a.path) || !isPathWithin(a.path, allowedRootsWithTmp))) {
          return false;
        }
        return true;
      });
      if (allSafeRead) {
        return {
          outcome: 'approve',
          riskLevel: 'low',
          reason: 'Approved read-only/list/search command within allowed directories',
          summary,
          response: { decision: 'accept' },
        };
      }
    }

    if (isSafeWorkspaceCommand(command, policy, allowedRootsWithTmp, cwd)) {
      return {
        outcome: 'approve',
        riskLevel: 'low',
        reason: 'Approved standard dev/test/inspection command within workspace',
        summary,
        response: { decision: 'accept' },
      };
    }
  }

  const reason = cwdAllowed
    ? 'Unrecognized command requires supervisor review'
    : `Command cwd (${cwd}) is outside allowed workspace directories`;
  return makeUncertainResult(
    policy,
    'medium',
    reason,
    summary,
    { pause: { decision: 'cancel' }, deny: { decision: 'decline' } },
  );
}

function evaluateFileChange(params, policy) {
  const grantRoot = params?.grantRoot ? String(params.grantRoot) : null;
  const summary = grantRoot ? `fileChange grantRoot=${grantRoot}` : `fileChange item=${params?.itemId || ''}`;
  const allowedRoots = getAllowedRoots(policy);

  if (policy?.sandbox === 'read-only') {
    return {
      outcome: 'deny',
      riskLevel: 'high',
      reason: 'Blocked file change under read-only sandbox policy',
      summary,
      response: { decision: 'decline' },
    };
  }

  if (grantRoot && SECRET_PATH_REGEX.test(grantRoot)) {
    return {
      outcome: 'deny',
      riskLevel: 'critical',
      reason: `Blocked file change targeting sensitive path: ${grantRoot}`,
      summary,
      response: { decision: 'decline' },
    };
  }

  if (!grantRoot || isPathWithin(grantRoot, allowedRoots) || policy?.allowWriteOutsideWorkdir) {
    return {
      outcome: 'approve',
      riskLevel: 'low',
      reason: grantRoot
        ? 'Approved file change within allowed workspace roots'
        : 'Approved workspace file change',
      summary,
      response: { decision: 'accept' },
    };
  }

  return makeUncertainResult(
    policy,
    'high',
    `File change grantRoot (${grantRoot}) is outside allowed workspace roots`,
    summary,
    { pause: { decision: 'cancel' }, deny: { decision: 'decline' } },
  );
}

function isFileSystemEntryAllowed(entry, policy, allowedRootsWithTmp) {
  if (!entry) return false;
  const access = entry.access;
  if (access === 'deny') return true;
  const p = entry.path;
  if (!p) return false;

  if (p.type === 'special') {
    const kind = p.value?.kind;
    if (access === 'read') return true;
    if (access === 'write') {
      if (policy?.sandbox === 'read-only') return false;
      return kind === 'project_roots' || kind === 'tmpdir' || kind === 'slash_tmp' || Boolean(policy?.allowWriteOutsideWorkdir);
    }
    return false;
  }

  const rawPath = p.type === 'path' ? p.path : p.pattern;
  if (!rawPath || SECRET_PATH_REGEX.test(rawPath)) return false;

  if (access === 'read') {
    return !OUT_OF_WORKSPACE_SYS_PATH_REGEX.test(rawPath) || isPathWithin(rawPath, allowedRootsWithTmp);
  }
  if (access === 'write') {
    if (policy?.sandbox === 'read-only') return false;
    return isPathWithin(rawPath, allowedRootsWithTmp) || Boolean(policy?.allowWriteOutsideWorkdir);
  }
  return false;
}

function evaluatePermissionsRequest(params, policy) {
  const reqPerms = params?.permissions || {};
  const allowedRootsWithTmp = [...getAllowedRoots(policy), os.tmpdir()];
  const granted = {};
  let requestedCount = 0;
  let grantedCount = 0;
  const deniedReasons = [];

  if (reqPerms.network && typeof reqPerms.network.enabled === 'boolean') {
    if (reqPerms.network.enabled === true) {
      requestedCount++;
      if (policy?.allowNetwork) {
        granted.network = { enabled: true };
        grantedCount++;
      } else {
        deniedReasons.push('network access disabled');
      }
    }
  }

  if (reqPerms.fileSystem) {
    const fsReq = reqPerms.fileSystem;
    const fsGranted = {};
    let hasFsGranted = false;

    if (Array.isArray(fsReq.entries) && fsReq.entries.length > 0) {
      const keptEntries = [];
      for (const entry of fsReq.entries) {
        requestedCount++;
        if (isFileSystemEntryAllowed(entry, policy, allowedRootsWithTmp)) {
          keptEntries.push(entry);
          grantedCount++;
        } else {
          deniedReasons.push(`fs ${entry?.access || '?'} denied`);
        }
      }
      if (keptEntries.length > 0) {
        fsGranted.entries = keptEntries;
        hasFsGranted = true;
      }
    }

    if (Array.isArray(fsReq.read) && fsReq.read.length > 0) {
      const keptRead = [];
      for (const p of fsReq.read) {
        requestedCount++;
        if (p && !SECRET_PATH_REGEX.test(p)) {
          keptRead.push(p);
          grantedCount++;
        } else {
          deniedReasons.push(`fs read denied: ${p}`);
        }
      }
      if (keptRead.length > 0) {
        fsGranted.read = keptRead;
        hasFsGranted = true;
      }
    }

    if (Array.isArray(fsReq.write) && fsReq.write.length > 0) {
      const keptWrite = [];
      for (const p of fsReq.write) {
        requestedCount++;
        if (
          policy?.sandbox !== 'read-only' &&
          p &&
          !SECRET_PATH_REGEX.test(p) &&
          (isPathWithin(p, allowedRootsWithTmp) || policy?.allowWriteOutsideWorkdir)
        ) {
          keptWrite.push(p);
          grantedCount++;
        } else {
          deniedReasons.push(`fs write denied: ${p}`);
        }
      }
      if (keptWrite.length > 0) {
        fsGranted.write = keptWrite;
        hasFsGranted = true;
      }
    }

    if (hasFsGranted) {
      granted.fileSystem = fsGranted;
    }
  }

  const summary = `permissions request (granted ${grantedCount}/${requestedCount})`;
  if (requestedCount === 0 || grantedCount === requestedCount) {
    return {
      outcome: 'approve',
      riskLevel: 'low',
      reason: 'Approved requested permissions within policy bounds',
      summary,
      response: { permissions: granted, scope: 'turn' },
    };
  }
  if (grantedCount > 0) {
    return {
      outcome: 'partial_approve',
      riskLevel: 'medium',
      reason: `Partially approved permissions (${deniedReasons.join('; ')})`,
      summary,
      response: { permissions: granted, scope: 'turn' },
    };
  }
  return makeUncertainResult(
    policy,
    'high',
    `Denied requested permissions (${deniedReasons.join('; ')})`,
    summary,
    {
      pause: { permissions: {}, scope: 'turn' },
      deny: { permissions: {}, scope: 'turn' },
    },
  );
}

function mapDecisionToLegacy(evalResult) {
  const decision = evalResult.response?.decision;
  let legacyDecision;
  if (decision === 'accept') {
    legacyDecision = 'approved';
  } else if (decision === 'cancel') {
    legacyDecision = 'abort';
  } else {
    legacyDecision = { denied: { rejection: evalResult.reason } };
  }
  return {
    ...evalResult,
    response: { decision: legacyDecision },
  };
}

/**
 * Evaluates an incoming Codex app-server approval or elicitation request.
 */
export function evaluateApprovalRequest(method, params, policy = {}) {
  switch (method) {
    case 'item/commandExecution/requestApproval':
      return evaluateCommandExecution(params, policy);
    case 'item/fileChange/requestApproval':
      return evaluateFileChange(params, policy);
    case 'item/permissions/requestApproval':
      return evaluatePermissionsRequest(params, policy);
    case 'execCommandApproval': {
      const cmd = Array.isArray(params?.command) ? params.command.join(' ') : String(params?.command || '');
      const adapted = evaluateCommandExecution({ command: cmd, cwd: params?.cwd, itemId: params?.callId }, policy);
      return mapDecisionToLegacy(adapted);
    }
    case 'applyPatchApproval': {
      const adapted = evaluateFileChange({ grantRoot: params?.grantRoot, itemId: params?.callId }, policy);
      return mapDecisionToLegacy(adapted);
    }
    case 'mcpServer/elicitation/request':
      return makeUncertainResult(
        policy,
        'medium',
        `MCP server elicitation (${params?.serverName || 'unknown'}) requires explicit approval`,
        `mcp elicitation: ${params?.serverName || 'unknown'}`,
        {
          pause: { action: 'cancel', content: null },
          deny: { action: 'decline', content: null },
        },
      );
    case 'item/tool/requestUserInput':
      return makeUncertainResult(
        policy,
        'medium',
        'Tool requested interactive user input',
        'tool user input request',
        {
          pause: { answers: {} },
          deny: { answers: {} },
        },
      );
    default:
      return {
        outcome: 'deny',
        riskLevel: 'medium',
        reason: `Unsupported server request method: ${method}`,
        summary: `unsupported method: ${method}`,
        response: null,
      };
  }
}
