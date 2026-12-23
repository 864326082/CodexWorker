---
name: codex-worker
description: >-
  Delegates hands-on coding work (implementing features, fixing bugs, refactoring,
  writing tests, investigating a codebase) to the local OpenAI Codex CLI (`codex exec`
  or headless `codex app-server --stdio` RPC for Goal & Antigravity auto-approval modes),
  while this agent acts as planner, dispatcher and reviewer to save its own tokens.
  Use when the user asks to let Codex do the work ("让 Codex 干活", "交给 Codex",
  "用 Codex 写", "use Codex"), or when a well-defined, sizeable coding task can be
  handed off and then verified.
---

# Codex Worker：反重力指挥监工，Codex CLI 干活

**分工**：本 Agent 负责 拆解任务 → 写任务单 / 设定 Goal → 派发与权限把关 → 验收 → 返工 / 接手兜底 → 向用户汇报；
读代码、改代码、调试这些耗 token 的工作交给本地 **Codex CLI**（消耗用户的 ChatGPT/Codex 额度，全程纯本地 CLI，不依赖或启动 Codex Desktop App）。

省 token 的核心：**不要自己先通读代码，不要通读 Codex 的完整日志和 diff。**

## 前置检查（首次使用时）

执行 `codex` 或读取 `~/.codex` 时，如果当前环境的 `run_command` 工具提供了沙箱绕过参数（如 `BypassSandbox`），请开启它以允许 Codex 联网并访问 `~/.codex`；若无该参数则直接调用（首次需由用户授权）：

- `codex --version`：未安装则运行 `npm i -g @openai/codex`
- `codex login status`：未登录则请用户**在自己的终端**运行 `codex login`（需要浏览器交互，不要代办）
- `node --version`：使用 Goal 模式或默认 `antigravity-auto` 审核模式时，需要本机有 Node.js（供 `scripts/codex-cli-runner.mjs` 驱动 Codex CLI 无头 RPC）

## 工作流程

### 1. 拆解与精准定位（最关键一步）
GPT-6.2 系列（Sol / Astra）字面服从度极高、缺乏自发深入探索的动力：**提示词越模糊，它干活越偷懒或越容易跑偏**。
省 token 不等于“盲派”！本 Agent 必须先花极少 token 用轻量查找（`rg -n`、`git ls-files`、读相关接口签名或报错栈）摸清以下信息再下任务：
1. **精确的入口文件路径、类名/函数名、涉及的上下游调用方**（不要只给一句话需求让 Codex 自己猜）。
2. **参考实现路径**（让 Codex 先看相邻代码再按同一风格写）。
3. **项目实际运行的测试/构建/lint 命令**。

大任务按功能边界拆成多个独立、可单独验收的小任务，依次派发；若需要 Codex 自行在多轮实现-验证闭环中持续推进直到达到可验证终态，启用 **Codex CLI Goal 模式**。

### 2. 写精准任务单（吃满 GPT-6.2 Sol 实力）
- 单轮明确任务：按 [task-template.md](./resources/task-template.md) 写成 UTF-8 XML 分块任务单，放在 `<Artifact Directory>/scratch/codex/task-NN.md`。
- 长程闭环目标（Goal 模式）：按 [goal-template.md](./resources/goal-template.md) 编写，提炼 `<goal_objective>` 传给 `-Goal`（或独立文件 `-GoalFile`），完整任务单传给 `-TaskFile`。
- 编写复杂任务单或返工前，建议参考 [gpt-6.2-sol-prompting.md](./references/gpt-6.2-sol-prompting.md)。

核心技巧：
- **XML 分块 + 前置审查标准（`<review_criteria>`）**：别像保姆一样逐行微操步骤，也别给模糊大词；直接给出精准坐标与“监工 Code Review 会重点查什么”，匹配 `xhigh` 推理深度。
- **别对思维与代码写“尽量简短”**：GPT-6.2 默认已很精简，只在 `<final_response_format>` 限制汇报篇幅，不要压抑它的正常实现与排查深度。
- **点明必须复用的既有模块 + 精准测试范围**：写出可复用的辅助类/连接池路径防重复造轮子；明确只为关键逻辑与回归点补测试，防止刷冗余单测。
- **硬性 `<definition_of_done>` 与停止线**：写清客观验收标准与禁止项（禁 `TODO`/占位符），做完即停，防止 Sol 偷懒或 Astra 过度重构。
- **按需启用子代理模式**：Codex 默认禁止自主拉起子代理。若任务适合并行加速（见下方“子代理并行模式”），在派发脚本中加上 `-Subagents`（或在反重力侧用多子代理并发）。
- 脚本派发新任务时会自动在 `task.md` 末尾附加 [guardrails.md](./resources/guardrails.md) 中的反懒惰执行铁律（如需禁用可传 `-NoGuardrails`）。

### 3. 派发
```powershell
pwsh -NoProfile -File "$HOME\.gemini\config\skills\codex-worker\scripts\run-codex.ps1" -TaskFile "<task-NN.md>" -WorkDir "<项目目录>" -OutDir "<Artifact Directory>/scratch/codex"
```
- 如工具存在 `BypassSandbox` 参数则设 `true`，否则直接执行。
- 小任务：`WaitMsBeforeAsync: 10000`。大任务：`WaitMsBeforeAsync: 500` +
  `NotificationTimeoutSeconds: 1800`，然后**结束本轮等待完成通知，不要轮询**。

#### 3.1 Codex CLI Goal 模式（持久目标闭环）
仅使用本地 Codex CLI（通过无头 `codex app-server --stdio` RPC 驱动，绝不启动 Codex Desktop App）：
- **什么时候用 Goal**：需要跨多步自主迭代、验证、修错直到达成明确客观终点（例如“修完所有模块并让全量测试与 lint 通过”）；简单 1～2 文件小改不需要开 Goal。
- **开启方式**：传 `-Goal "<可验证目标>"` 或 `-GoalFile "<goal.md>"`，可选配 `-GoalTokenBudget <tokens>` 与 `-MaxGoalTurns <轮数>`（默认读取 `config.json` 中 `8` 轮）。
- **控制既有 Goal 会话**：
  - 查看状态：`-GoalAction get -SessionId <id>`
  - 暂停：`-GoalAction pause -SessionId <id>`
  - 续跑：`-GoalAction resume -SessionId <id>`（可附带新 `-TaskFile`）
  - 清除：`-GoalAction clear -SessionId <id>`

#### 3.2 权限审核模式（默认反重力自动审核 + 可选无审核模式）
当 Codex CLI 在执行期间请求命令执行、越界文件写入、额外权限或联网审批时，支持三种模式（默认 `antigravity-auto`）：

1. **`-ApprovalMode antigravity-auto`（默认，推荐）**
   - 由反重力侧审核引擎（`scripts/approval-reviewer.mjs`）拦截并实时自动评估 Codex CLI 的每条权限请求，并将每笔裁决写入 `approvals.jsonl` 与报告摘要：
     - **自动放行**：工作区（及 `-AddDir`）内的常规读取、搜索、构建、测试、格式化、安全 `git` 查询/暂存操作、工作区内文件修改。
     - **直接拦截**：破坏性系统/磁盘命令（如 `rm -rf /`、`Format-Volume`、`diskpart`、`curl|sh`）、`git push --force`/`reset --hard`/`clean -fdx`、敏感凭据访问（`~/.ssh`、`~/.aws`、`~/.codex/auth.json`）、未授权联网/`git push`、`read-only` 沙箱下的写操作。
     - **模糊/越界请求处理（`-OnUncertain`）**：默认 `decline`（拒绝该动作并让 Codex 在边界内继续尝试）；如希望由反重力主 Agent 人工研判后再放行，传 `-OnUncertain pause`——脚本会暂停当前 turn 并返回退出码 `15`（`needs_approval`）及 `pending-approval.json`，本 Agent 研判后可通过 `-SessionId <id>` 配合 `-AllowCommandPattern` / `-AllowNetworkHost` / `-AddDir` / `-Network` 续跑。
2. **`-ApprovalMode codex-auto`**
   - 交由 Codex CLI 内置 Guardian 自动审核（`codex exec --approve-for-me`、`--approvals-reviewer auto-review` 或旧版 `approvals_reviewer=auto_review`）；在 RPC / Goal 模式下同样会将 Guardian 审核事件（`item/autoApprovalReview/completed`）记录到 `approvals.jsonl` 并在报告汇总。
3. **`-ApprovalMode none`（无审核模式 — 必须先征得用户同意）**
   - 对应彻底跳过所有权限确认与沙箱隔离（`approvalPolicy = never` + `danger-full-access`，或在 `codex exec` 中使用 `--dangerously-bypass-approvals-and-sandbox`）。
   - **强制前置授权铁律**：**严禁本 Agent 私自启用无审核模式**；必须先向用户说明风险（跳过全部命令/文件审批与沙箱保护）及作用目录，**获得用户明确允许后**，方可同时传入 `-ApprovalMode none -UserApprovedNoReview`（未传 `-UserApprovedNoReview` 时脚本会直接拒绝启动 Codex 并返回退出码 `16`）。

#### 参数一览

| 参数 | 说明 |
|---|---|
| `-Sandbox read-only \| workspace-write \| danger-full-access` | 沙箱级别（默认 `workspace-write`；`danger-full-access` 必须配合 `-ApprovalMode none -UserApprovedNoReview`） |
| `-ApprovalMode antigravity-auto \| codex-auto \| none` | 权限审核模式（默认读 `config.json` 为 `antigravity-auto`） |
| `-UserApprovedNoReview` | 仅当用户明确同意后才可与 `-ApprovalMode none` 联用 |
| `-OnUncertain decline \| pause` | `antigravity-auto` 遇到模糊/越界请求时的策略（默认 `decline`） |
| `-AllowCommandPattern <regex[]>` | 本次额外允许的安全命令正则（仍受硬拦截红线约束） |
| `-AllowNetworkHost <host[]>` | 按域名最小权限放行联网审批（如 `registry.npmjs.org`、`*.pypi.org`，无需开启全网 `-Network`） |
| `-AddDir <dir[]>` | 允许额外读写的目录列表 |
| `-Goal <text>` / `-GoalFile <path>` | 启用 Codex CLI Goal 模式并设置持久目标 |
| `-GoalTokenBudget <n>` | Goal token 预算上限 |
| `-GoalAction set\|get\|pause\|resume\|clear` | 控制已有 Goal 会话（`get`/`pause`/`clear` 需配合 `-SessionId`） |
| `-MaxGoalTurns <n>` | Goal 模式单次运行最大续跑轮数（默认 `8`） |
| `-Subagents` | 开启 Codex 内置并行子代理（注入 `resources/subagents.md` 协作规范） |
| `-Worktree` | 透传 `codex exec --worktree`（仅限 `codex exec` 模式；Goal / `antigravity-auto` 请先手动建 worktree 再传 `-WorkDir`） |
| `-SessionId <id>` | 续接已有 Codex 会话（返工、追问、Goal 控制） |
| `-Network` | 允许 Codex 联网（如安装依赖），仅在需要时使用 |
| `-Model <name>` | 本次覆盖 Codex 模型 |
| `-Effort <level>` | 本次覆盖思考程度：`low` `medium` `high` `xhigh` `max` `ultra`；CLI 0.180.0+ 支持时自动用原生 `--effort`，旧版兼容 `-c`；续跑未传则继承会话设置 |
| `-TimeoutMinutes <n>` | 单次尝试看门狗超时（默认读取 config.json，90 分钟） |
| `-MaxRetries <n>` | 网络/意外中断自动 resume 重试次数（默认 2） |
| `-QuotaGuardPercent <n>` | 预检配额阈值百分比（默认 98，超出则拒绝启动） |
| `-Force` | 跳过本地配额预检强行派发（仅当用户明确要求时使用） |
| `-NoGuardrails` | 新任务不自动附加 `resources/guardrails.md` 反懒惰铁律 |
| `-SkipGitCheck` | 目录不是 git 仓库时使用 |

**模型与思考程度**：优先级为 脚本参数 > [config.json](./config.json)（技能默认值）>
`~/.codex/config.toml`（Codex 全局默认）。
- 默认使用 `config.json` 里的 `gpt-6.2-sol` + `xhigh`：适合明确规格的功能开发、常规修复与测试编写。
- 复杂架构重构、跨多模块疑难 Bug 定位，或 Sol 返工 1 轮仍浮于表面时，可用 `-Model gpt-6.2-astra -Effort max` 攻坚（此时务必在任务单里写死停止线与禁止无关重构，防止 Astra 过度设计）。
- 纯机械小改动（改名、改文案、格式化）才可主动降到 `-Effort medium` 省额度。
- 用户要求改默认值时修改 `config.json`；可用模型列表可通过 `codex debug models` 查看。

脚本输出：`status`、`engine`、`approval`、`session_id`、Codex 配额快照、`goal`（如有）、`baseline`、Codex token 用量、`approval review summary`（如有拦截/放行记录）、Codex 最终回复（或中断前进度）、`git status --short`、`git diff --stat`。
完整日志在 `run_dir` 下的 `events-*.jsonl` / `stderr-*.log` / `approvals.jsonl`，**除非排错或审计需要，不要通读完整日志**。

### 4. 验收（由浅入深，足够判断即停）
1. 读脚本报告：结果、审批摘要（确认没有异常拒绝导致功能残缺）、改动文件是否越界（对照任务单的修改范围）。
2. **自己运行验收命令**（测试 / 构建 / lint）。这一步不能省，不能只信 Codex 自述。
3. 只对风险点抽查：`git diff -- <具体文件>`。改动小，或涉及安全、数据、公共接口时，才看完整 diff。

### 5. 返工
如果 Codex 漏改调用方、留了 TODO 或没真跑测试，先检查原任务单是否写得过于笼统。
写 `feedback-NN.md`：补齐漏掉的文件路径/边界条件 + 具体问题（附失败命令和关键报错）+ 期望结果 + 验收命令，
然后用 `-SessionId <上次的 session_id>` 续接派发（Goal 会话续跑可配合 `-GoalAction resume`）。
最多返工 3 轮，仍不合格就停止，向用户说明情况，询问是自己接手还是调整方案。

### 6. 中断与额度耗尽处理（兜底机制）

脚本退出码和 `status` 字段含义及应对规则：

| `status` (退出码) | 含义 | 本 Agent 应对规则 |
|---|---|---|
| `ok` (`0`) | 正常完成（或 Goal 已达成） | 进入第 4 步验收 |
| `goal_paused` (`0`) | Goal 已按指令暂停 | 向用户汇报当前进度，待指示后用 `-GoalAction resume -SessionId <id>` 继续 |
| `quota_exhausted` (`10`) | 5h / 周额度用完（含运行前预检直接拦截，或中途撞上限） | **不要换模型，不要重试**。直接进入**“监工接手”**流程（见下），并在回复里明确告知用户 Codex 额度已用尽及预计重置时间、改由本 Agent 接手完成 |
| `auth` (`11`) | 未登录或登录失效 | **不要接手也不要重试**。立刻停下来，请用户在自己的终端执行 `codex login`，保留 `session_id` 和当前 `baseline` 待登录后再继续 |
| `transient` (`12`) / `interrupted` (`14`) | 网络断流、服务端 5xx、意外中断 | 脚本已自动用原 `session_id` 退避重跑了最多 `max_retries` 次。若仍失败：先看进展——若已做出大半，由本 Agent 接手收尾；若刚起步且只是网络抖动，可询问用户稍后再派还是直接接手 |
| `timeout` (`13`) | 超过 `timeout_minutes`（脚本已强杀整个 Codex 进程树） | 先看 `baseline` diff 与进度：若接近完成（如只差收尾或跑测试），由本 Agent 接手收尾；若任务过大导致超时，把剩余目标拆小再派，或接手完成。禁止原封不动重跑同一超大任务 |
| `needs_approval` (`15`) | `-OnUncertain pause` 触发，有模糊或越界权限请求等待主 Agent 研判 | 读取报告中的 `pending approval`（或 `pending-approval.json`）：安全则用 `-SessionId <id>` 配合 `-AllowCommandPattern` / `-AddDir` / `-Network` 续跑；高危需全放行则先询问用户，获准后再启用 `-ApprovalMode none -UserApprovedNoReview`；不可接受则驳回或由本 Agent 接手 |
| `approval_required` (`16`) | 尝试启用 `-ApprovalMode none` 或 `danger-full-access`，但缺少 `-UserApprovedNoReview` | **禁止绕过**。先向用户清晰说明无审核模式的风险与范围并征求同意，获得明确允许后再带 `-UserApprovedNoReview` 重新派发 |
| `goal_blocked` (`17`) | Codex 判定 Goal 阻塞无法继续 | 读错误/最后回复定位阻塞原因（缺依赖/需求矛盾/权限受限），解决阻塞后用 `-SessionId` 续跑或询问用户 |
| `goal_budget_limited` (`18`) | Goal 达到 `-GoalTokenBudget` 预算上限 | 评估当前进度：接近完成则由本 Agent 接手收尾，或向用户确认是否调高预算后继续 |
| `goal_max_turns` (`19`) | 达到 `-MaxGoalTurns` 轮数上限仍未完结 | 检查进展与测试缺口：决定是调大 `-MaxGoalTurns` 续接、补充更明确的任务单，还是由本 Agent 接手收尾 |
| `failed` (`1`) | 参数、模型或配置错误 | 读报告中的 `errors` 或 `stderr` 末尾 20 行：如果是调用参数问题（如缺 `-SkipGitCheck`）修好后重派；否则排错或向用户说明 |

#### 监工接手（Takeover）流程
当由本 Agent 接手 Codex 未竟工作时，**必须先检查半成品再动手**，防止残缺改动破坏仓库：
1. 查看报告里的 `progress before stopping`（`todo_list`、`files touched`、`new untracked files`、`last codex message`）。
2. 检查工作区实际变更：运行 `git diff <baseline>`（若无 baseline 则看 `git diff`）查看已跟踪文件的改动，并核查报告中列出的新增文件。
3. 判断半成品质量：
   - 可用：保留已做对的部分，从断点接着写完剩余要求。
   - 残缺严重 / 思路跑偏：先只回退或删除烂尾部分，再按原任务单实现。
4. 完成后同样跑完整验收命令再向用户汇报（同时附上本次 Codex 已消耗的 token / 遗留 `session_id` / 重置时间）。

### 7. 汇报
告诉用户：完成了什么、验收结果、改动文件、session_id（以及如发生中断/接手、Goal 状态变更、或权限审核拦截/放行情况，说明原因与处理结果）、遗留风险。
不要替用户 commit，除非用户要求。

## 子代理并行模式（快速完成大任务）

当用户要求“用子代理模式 / 并行加速”，或大任务可明确拆成互不重叠的子模块时，可按场景选用两种并行模式：

| 适用场景 | 选用模式 | 特点 |
|---|---|---|
| 单仓内多模块调研、大重构、同步改模块 A/B 或边改边写测试（共享环境、无需事后合并） | **模式 A：Codex 内置子代理**（`run-codex.ps1 -Subagents`） | 零工作区合并成本；Codex 主代理用 `spawn_agent` 最多 4 槽位并发，最后自己统一跑全量测试 |
| 2～4 个完全独立的子功能、跨目录改造、各自需独立测试与返工闭环 | **模式 B：反重力并行子代理 + 独立 Worktree**（`define_subagent` + `invoke_subagent`） | 各子代理上下文与工作目录完全隔离、互不覆盖，主 Agent 最后统一合入并跑集成验收 |

### 模式 A：Codex 内置子代理（`-Subagents`）
1. 在任务单中把职责拆成 2～3 块**文件路径完全不重叠**的子任务，写清公共接口约定。
2. 派发时加上 `-Subagents`：脚本会自动注入 [subagents.md](./resources/subagents.md)（授权 `spawn_agent`、强制 `fork_turns="none"`、禁止双写同一文件、要求 `/root` 最后统一收口验收）。
3. 注意：**小任务（只改 1～2 个文件）不要加 `-Subagents`**，以免白耗协调开销。

### 模式 B：反重力并行子代理 + 独立 Git Worktree
1. **建立隔离工作区**：
   - 若是 `read-only` 并行调研/代码审查：无需建 worktree，直接并发调用 `invoke_subagent`。
   - 若是编码修改任务：先在主仓库为每个分片创建独立 worktree（例如：`git worktree add ../<repo>-wt-1 -b codex/slice-1`），确保文件/分支互不冲突。
2. **定义并并发派发**：
   - 用 `define_subagent` 定义 `codex-dispatcher`（`EnableWriteTools: true`），要求其：读取 `codex-worker/SKILL.md` → 为分片写精准 `task-NN.md` → 在指定 `-WorkDir`（对应 worktree）运行 `run-codex.ps1` → 跑该模块验收命令 → 不合格则用 `-SessionId` 返工（最多 3 轮）→ 若遇到 `quota_exhausted` 则按接手规则收尾 → 向主 Agent 汇报改动摘要、验收命令结果、`session_id` 和分支名。
   - 在同一个回合内并发调用 `invoke_subagent`（建议 **2～4 个并发**，防止瞬间打光 5h 额度），然后**停止调用工具等待所有子代理回报**。
3. **合并与集成验收**：
   - 全部子代理回报通过后，主 Agent 在主仓库依次合入各分支（`git merge --no-ff codex/slice-1` 等），清理临时 worktree（`git worktree remove`）与临时分支。
   - 在主仓库运行**全量集成测试 / 构建**，确认无跨模块冲突后再向用户汇报。
4. **并发额度控制**：
   - 多子代理并行会按并发倍数消耗 5h 额度；若最近快照显示 5h 已用 ≥ 70%，建议将并发数降到 2 个以内或改用单代理；一旦任一子代理返回 `quota_exhausted`（退出码 `10`），立即停止新派发并转为接手模式。

## 规则
- 同一目录同一时间只允许一个 Codex 写任务；Codex 运行期间，本 Agent 不修改该目录。
- 需要并行时，先用 `git worktree add ../<repo>-<task> -b <branch>` 建立独立工作区，分别作为 `-WorkDir`，验收后再合并。
- **未经用户明确许可，严禁使用 `-ApprovalMode none`、`--dangerously-bypass-approvals-and-sandbox` 或 `-Sandbox danger-full-access`**；使用前必须先向用户说明风险并取得同意，且传入 `-UserApprovedNoReview`。
- 用户明确只想让本 Agent 自己做的任务，不要派给 Codex。
