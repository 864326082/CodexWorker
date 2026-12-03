# CodexWorker

一个面向 **Google Antigravity** 的技能（Skill）：由 Antigravity 大模型担任**指挥官与监工**（拆解定位、写精准任务单、跑测试验收、打回返工），把耗费大量上下文 token 的读代码、改代码、调试工作交给本地 **OpenAI Codex CLI (`codex exec`)** 执行。

## 核心特性

- **省 Token 监工流**：`run-codex.ps1` 屏蔽冗长执行过程，仅返回精简报告（状态、`session_id`、token 消耗、配额快照、`baseline`、Codex 最终回复、`git status` / `diff --stat`）。
- **精准指挥 GPT-6.2 Sol / Astra**：
  - 默认 `gpt-6.2-sol` + `xhigh`（可在 `config.json` 修改），复杂跨模块攻坚可切 `gpt-6.2-astra` + `max`。
  - 采用 XML 分块任务单（含 `<review_criteria>` 前置审查标准）与自动注入的反懒惰执行铁律（`resources/guardrails.md`）。
  - 内置 `references/gpt-6.2-sol-prompting.md` 实战调优指南。
- **双层子代理加速**：
  - **模式 A**：`-Subagents` 开启 Codex 原生并发子代理（`spawn_agent`，最多 4 槽位），适合单仓分片加速。
  - **模式 B**：Antigravity `invoke_subagent` + 独立 `git worktree`，适合互不依赖的多模块并行开发与各自返工闭环。
- **额度耗尽与中断兜底**：
  - 运行前跨 `~/.codex/sessions` 预检配额，额度耗尽直接拦截并给出预计重置时间，由 Antigravity 直接接手收尾。
  - 每次运行前记录 Git `baseline` 快照与新增文件，支持 `transient` / `interrupted` 自动指数退避 `resume` 重试，以及 `timeout` 强杀进程树防残留。

## 安装与使用

1. **安装并登录 Codex CLI**
   ```bash
   npm install -g @openai/codex
   codex login
   ```
2. **安装本 Skill 到 Antigravity 全局技能目录**
   ```powershell
   git clone https://github.com/864326082/CodexWorker.git "$HOME\.gemini\config\skills\codex-worker"
   ```
3. **在 Antigravity 中触发**
   直接说：“让 Codex 干活：……”、“交给 Codex 实现 ……”，或“用子代理模式让 Codex 处理 ……”。

## 目录结构

- `SKILL.md` — 技能主指令（指挥、验收、返工、中断接手与双层子代理工作流）
- `config.json` — 默认模型、思考程度、超时、重试与配额守卫阈值
- `scripts/run-codex.ps1` — PowerShell 调度与报告包装脚本
- `resources/task-template.md` — XML 结构化任务单模板
- `resources/guardrails.md` — 自动注入的执行铁律
- `resources/subagents.md` — Codex 内置子代理协作规范
- `references/gpt-6.2-sol-prompting.md` — GPT-6.2 Sol / Astra 提示词调优手册
