<!--
Goal 模式任务单模板：
1. 将 <goal_objective> 中的内容提炼为一句可验证的停止条件，传给 run-codex.ps1 的 -Goal（或写入独立文件传给 -GoalFile）。
2. 将下方完整 XML 任务单写入 task-NN.md，传给 -TaskFile。
-->

<goal_objective>
Complete <target feature / fix> and verify all acceptance commands (<test / build / lint>) pass without skipping or relaxing assertions; stop once verified.
</goal_objective>

<task>
用一两句话说明本次 Goal 的总目标、核心输入输出以及跨多轮推进的验收边界。
</task>

<context>
- 核心入口文件与符号：`<path/to/file>`（`<ClassName / functionName / 行号范围>`）
- 必须复用的既有模块/工具：`<path/to/reusable_helper>`
- 相邻参考实现（如有）：`<path/to/reference>`
- 相关调用方/影响面：`<path/to/callers>`
- 本地验证命令：`<精确的 test / build / lint 命令>`
</context>

<requirements>
- 先追根溯源排查上述调用方、数据流与边界条件，再分步推进实现。
- <具体功能要求 1：数据结构、状态流转、接口契约>
- <具体功能要求 2：异常分支、边界条件、兼容性要求>
- 复用现有基础设施，不引入未授权依赖；仅针对核心逻辑与回归风险补充必要测试。
</requirements>

<review_criteria>
监工 Code Review 时将重点检查：
1. <关键正确性/边界/异常处理检查项>
2. <性能、并发安全或向下兼容性检查项>
3. 无 `TODO`、占位符、省略代码块，且未改动无关文件。
</review_criteria>

<constraints>
- 只允许修改：`<允许修改的文件 / 目录精确范围>`
- 权限边界：默认运行在反重力自动审核模式，仅允许访问工作区及声明的 `-AddDir`；禁止越权写外部路径、读取敏感凭据或擅自 `git push`。
- 绝对禁止：修改未提及的公共 API 签名 / 改动无关模块 / 删除或放宽既有测试 / 执行 `git commit` 或 `push`
- 停止线：满足 `<definition_of_done>` 并跑通全量验证后，将 Goal 标记为完成并立即停止。
</constraints>

<definition_of_done>
- [ ] <客观可验证的功能/边界条件 1>
- [ ] <客观可验证的异常/兼容性条件 2>
- [ ] 本地实际运行 `<精确的测试 / 构建 / lint 命令>` 全部通过（零跳过、零新增报错）
</definition_of_done>

<final_response_format>
注意：仅限制最终汇报篇幅（不超过 300 字），思考与代码实现务必完整严谨：
1. 结果与 Goal 状态：完成 / 阻塞 / 达到上限
2. 改动文件：每个文件一句话说明改了什么
3. 已运行的验证命令及真实输出摘要（禁止省略未测项）
4. 未解决的问题、做出的假设或需要监工决定的事项
</final_response_format>
