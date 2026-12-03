# GPT-6.2 Sol（及 Astra）高阶提示词指南

整理自 OpenAI 官方 GPT-6.2 指南、Codex 文档，以及 X / Reddit (`r/codex`) 等开发者社区的实战总结。核心目的：**把 `gpt-6.2-sol`（默认 `xhigh`）的潜力吃满，同时避免“字面偷懒”与“盲目过度工程化”。**

---

## 一、模型底层性格：为什么必须这样写

1. **高度字面服从（Literal Adherence）**：不会脑补你没说出来的隐含期望；任务单写得宽泛，它就只做最小表面动作。
2. **默认偏向直奔主题（No Need for "Be Concise"）**：GPT-6.2 本身已经比前代精简；在要求里写“尽量简短”会让它跳过关键边界检查或缩减实现细节。
   - **正确做法**：**不要限制思考与写代码的篇幅**，只在 `<final_response_format>` 限制返回给监工的汇报字数；把省出来的篇幅用来讲清背景、已知前提和验收标准。
3. **有明确的 `xhigh` 预算匹配要求**：使用 `xhigh` 时，输入上下文如果只有干瘪一句话，深推理会空转或发散；给出清晰坐标 + 审查点，才能把推理算力全部砸在刀刃上。
4. **Sol vs Astra 分工**：
   - **`gpt-6.2-sol` (`xhigh`)**：日常开发主力（新功能、Bug 修复、重构、审查）。速度更快、省额度、风格干净，但极度依赖清晰的完成门控与边界。
   - **`gpt-6.2-astra` (`max`)**：重武器（跨多服务/微服务纠缠 Bug、深层架构设计、自主多子代理并发攻坚）。缺乏停止线时会过度重构或钻微优化牛角尖，必须写死停止线。

---

## 二、发挥 `gpt-6.2-sol` 最强实力的 6 个技巧

### 1. 用 XML 标签分块，别写一大段散文
Sol 对 `<task>` / `<context>` / `<requirements>` / `<review_criteria>` / `<constraints>` / `<definition_of_done>` 等 XML 分块的解析精度显著高于混杂 Markdown。结构清晰，它就不会把“背景说明”当成“待实现需求”。

### 2. 把“监工的 Review Criteria（审查标准）”前置写进任务单
不要像保姆一样逐行教它先打开哪个文件、再声明哪个变量；**像给资深同事派活一样，直接告诉它你一会儿 Code Review 会盯着查什么**：
- 差：“先查 `auth.ts`，再加个 try/catch，最后写个超时处理……”
- 强：`<review_criteria>` 中写明“Review 时会重点核查：1）网络超时与重试幂等性；2）复用 `app/db/redis.py` 连接池；3）未破坏 `/v1/login` 既有响应格式”。

### 3. 显式给出“复用目标”与“参考样式”
GPT-6.2 官方编码调优高度响应“Reuse First”指令：
- 在 `<context>` 里直接点名现有的工具类、基类、连接池或类似功能文件，明确要求**复用既有抽象与约定**，避免它另起炉灶写重复逻辑。

### 4. 把“完成定义（Definition of Done）”写成硬门控
Sol 的字面结束条件必须客观可验证，防止它还没验证全就提前收工：
- 明确写出要通过哪些行为条件 + 必须跑通哪条本地命令。
- 明确禁止 `TODO`、占位符、注释省略代码、跳过/放宽测试。

### 5. 精准控制测试范围，避免刷冗余测试
社区实测 GPT-6.2 有时会对微小样板改动狂写大量低价值测试。应在 `<requirements>` 写清：
- 必须运行哪些现有测试；
- 仅针对**核心业务逻辑、本次修复的回归风险点、关键边界**补充测试，不为纯样板代码刷单测。

### 6. 返工尽量走同一会话 `resume`，保持推理前缀稳定
OpenAI 官方提示：在会话中途篡改前置系统设定会导致底层推理链缓存失效。本技能返工使用 `codex exec resume`（且不重复注入头部提示词），能够延续 Sol 已经建立的上下文推理缓存并降低耗时与消耗。

---

## 三、Bad vs Pro 任务单对比

**差（典型偷懒诱因）**：
> 帮我给登录接口加上限流，注意性能，写好测试。

**强（Sol `xhigh` 满血版）**：
```xml
<task>
为敏感认证接口添加基于 Redis 的限流中间件，防止暴力破解。
</task>

<context>
- 路由入口：`app/api/auth.py`（`login`, `reset_password`）
- 必须复用的 Redis 连接池：`app/db/redis.py`（`get_redis_client`）
- 令牌桶参考实现：`app/core/security.py`（`TokenBucket`）
- 相关测试：`tests/test_security.py`；运行命令：`pytest tests/test_security.py -q`
</context>

<requirements>
- 复用 `get_redis_client` 与 `TokenBucket` 约定，不引入新的第三方限流库。
- 覆盖 Redis 不可用时的降级策略（fail-open 并记录 warning 日志，不可阻塞正常登录）。
- 仅在 `tests/test_security.py` 中为限流命中（429 + `Retry-After`）与 Redis 故障降级补充回归测试，不要重构其他无关用例。
</requirements>

<review_criteria>
Code Review 时我将重点检查：
1. 未修改 `login` / `reset_password` 正常响应体结构。
2. 限流 Key 同时考虑 IP 与账号维度，且设置了 TTL 避免内存泄漏。
3. 全量代码落地，无 `TODO` 或硬编码阈值（配置项放入 `app/core/config.py` 已有 Settings）。
</review_criteria>

<definition_of_done>
- `app/api/auth.py`、`app/core/config.py`、`tests/test_security.py` 改动完整。
- 本地实际运行 `pytest tests/test_security.py -q` 与项目既有类型检查命令全部通过。
</definition_of_done>
```
