# CodexWorker

一个面向 **Google Antigravity** 的技能（Skill）：由 Antigravity 大模型担任**指挥官与监工**（拆解定位、写精准任务单、控制 Goal、把关权限审批、跑测试验收、打回返工），把耗费大量上下文 token 的读代码、改代码、调试工作交给本地 **OpenAI Codex CLI** 执行（全程纯本地 Codex CLI，不依赖也不启动 Codex Desktop App）。

## 核心特性

- **省 Token 监工流**：`run-codex.ps1` 屏蔽冗长执行过程，仅返回精简报告（状态、执行引擎、权限审核摘要、Goal 状态、`session_id`、token 消耗、配额快照、`baseline`、Codex 最终回复、`git status` / `diff --stat`）。
- **Codex CLI Goal 模式（持久目标闭环）**：
  - 通过 Codex CLI 内置无头 stdio JSON-RPC（`codex app-server --stdio`）原生调用 `thread/goal/set|get|clear`，支持 `-Goal` / `-GoalFile`、`-GoalTokenBudget`、`-MaxGoalTurns` 与 `-GoalAction set|get|pause|resume|clear`。
  - 自动跟踪 `active` / `complete` / `blocked` / `budgetLimited` / `usageLimited` / `paused` 状态并在单轮未结束时自动续推。
- **三档权限审核机制（默认反重力自动审核）**：
  - **`antigravity-auto`（默认）**：由 `scripts/approval-reviewer.mjs` 在反重力侧实时自动评估命令、文件写入、额外权限与联网请求——工作区安全开发/测试命令自动放行，破坏性命令/敏感凭据/未授权越界与 `git push` 自动拦截，并输出审计日志 `approvals.jsonl`；支持 `-AllowNetworkHost` 按域名最小权限放行及 `-OnUncertain pause` 暂停交由主 Agent 研判。
  - **`codex-auto`**：交由 Codex CLI 内置 Guardian 自动审核（`--approve-for-me` / `--approvals-reviewer auto-review`，旧版兼容 `approvals_reviewer=auto_review`），在 RPC / Goal 模式下同样汇总 Guardian 审核结果至 `approvals.jsonl` 与报告摘要。
  - **`none`（无审核模式，强制用户授权）**：彻底跳过审批与沙箱，必须提前取得用户明确允许并同时传入 `-ApprovalMode none -UserApprovedNoReview`，否则脚本会在启动 Codex 前直接拦截（退出码 `16`）。
- **精准指挥 GPT-6.2 Sol / Astra**：
  - 默认 `gpt-6.2-sol` + `xhigh`（可在 `config.json` 修改），复杂跨模块攻坚可切 `gpt-6.2-astra` + `max`。
  - 默认模型和推理强度只用于新会话；按 `-SessionId` 续跑或自动重试恢复会话时，不会重新套用 `config.json` 的默认值。仅显式传入的 `-Model` / `-Effort` 会覆盖对应设置，两项可独立指定。原生 `codex exec resume` 的会话设置保留需 Codex CLI 0.178.0 或更新版本。
  - Codex CLI 0.180.0 起原生支持 `--effort` 和 `--approvals-reviewer`。Worker 自动检查本机 CLI 的 `exec --help` / `exec resume --help`（每种入口每次运行最多一次，不消耗模型额度），支持时优先使用原生选项；旧版或检查失败时仍用 `-c` 兼容写法。RPC / Goal 路径及默认审批模式保持不变。
  - 采用 XML 分块任务单（含 `<review_criteria>` 前置审查标准）与自动注入的反懒惰执行铁律（`resources/guardrails.md`）。
  - 内置 `references/gpt-6.2-sol-prompting.md` 实战调优指南。
- **双层子代理加速**：
  - **模式 A**：`-Subagents` 开启 Codex 原生并发子代理（`spawn_agent`，最多 4 槽位），适合单仓分片加速。
  - **模式 B**：Antigravity `invoke_subagent` + 独立 `git worktree`，适合互不依赖的多模块并行开发与各自返工闭环。
- **额度耗尽与中断兜底**：
  - 运行前跨 `~/.codex/sessions` 预检配额，额度耗尽直接拦截并给出预计重置时间，由 Antigravity 直接接手收尾。
  - 每次运行前记录 Git `baseline` 快照与新增文件，支持 `transient` / `interrupted` 自动指数退避 `resume` 重试，以及 `timeout` 强杀进程树防残留。

## 安装与使用

1. **安装并登录 Codex CLI（需 Node.js）**
   ```bash
   npm install -g @openai/codex
   codex login
   ```
2. **安装本 Skill 到 Antigravity 全局技能目录**
   ```powershell
   git clone https://github.com/864326082/CodexWorker.git "$HOME\.gemini\config\skills\codex-worker"
   ```
3. **在 Antigravity 中触发 / 手动调用示例**
   - 直接说：“让 Codex 干活：……”、“用 Codex Goal 模式完成 …… 并跑通全量测试”。
   - PowerShell 手动调用示例：
     ```powershell
     # 默认反重力自动审核 + Goal 模式（可按域名最小权限放行联网）
     pwsh -NoProfile -File .\scripts\run-codex.ps1 -WorkDir D:\MyProject -TaskFile .\task.md -Goal "Complete feature X and pass npm test" -GoalTokenBudget 120000 -AllowNetworkHost registry.npmjs.org,*.pypi.org

     # 查看或清除已有会话的 Goal
     pwsh -NoProfile -File .\scripts\run-codex.ps1 -WorkDir D:\MyProject -SessionId <id> -GoalAction get
     pwsh -NoProfile -File .\scripts\run-codex.ps1 -WorkDir D:\MyProject -SessionId <id> -GoalAction clear

     # 无审核模式（必须先征得用户同意）
     pwsh -NoProfile -File .\scripts\run-codex.ps1 -WorkDir D:\MyProject -TaskFile .\task.md -ApprovalMode none -UserApprovedNoReview
     ```

## 测试

```powershell
node --test tests/approval-reviewer.test.mjs tests/codex-cli-runner.test.mjs
pwsh -NoProfile -File tests/run-codex-guardrails.test.ps1
```

## 目录结构

- `SKILL.md` — 技能主指令（指挥、Goal 模式、权限审核、验收、返工、中断接手与双层子代理工作流）
- `config.json` — 默认模型、思考程度、审批策略、Goal 参数、超时、重试与配额守卫阈值
- `scripts/run-codex.ps1` — PowerShell 调度、安全门控与紧凑报告包装脚本
- `scripts/codex-cli-runner.mjs` — Codex CLI 无头 stdio JSON-RPC 驱动器（纯本地 Codex CLI，支持 Goal 与实时权限回调）
- `scripts/approval-reviewer.mjs` — 反重力侧权限自动审核策略引擎
- `resources/task-template.md` — XML 结构化单轮任务单模板
- `resources/goal-template.md` — XML 结构化 Goal 模式任务单模板
- `resources/guardrails.md` — 自动注入的执行铁律
- `resources/subagents.md` — Codex 内置子代理协作规范
- `references/gpt-6.2-sol-prompting.md` — GPT-6.2 Sol / Astra 提示词调优手册
- `tests/` — 审批策略单测、Mock RPC 集成测试与 PowerShell 安全门控测试
