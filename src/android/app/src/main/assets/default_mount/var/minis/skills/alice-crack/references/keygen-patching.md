# 密钥与补丁

**读取条件**：Keygen、序列号生成、补丁、校验逻辑定位与本地验证。

本索引包含 9 个主归组模块。只在任务命中本领域时读取，不要为了比较分数读取其他领域索引。

## 选择规则

1. 先按用户目标和当前输入筛除不相关模块。
2. 候选能力接近时优先评分更高者；无评分不等于不可用。
3. 默认先读一个模块，明确存在能力缺口时再增加，每阶段最多 4 个。
4. 没有合适候选时返回 `../SKILL.md`，或使用模型自带知识规划并告知用户步骤、成本和交付路径。

## 模块索引（已评分项按分数降序）

- `crack-keygen` 【6/10】 — 软件授权分析（keygen/补丁/license 旁路）
- `full-crack` 【5/10】 — 完整破解工作流
- `keygen-build` 【4/10】 — 注册机逆向与生成
- `dotnet-bypass` 【3/10】 — .NET 授权绕过（Mono/Unity 许可）
- `binary-protection-bypass` — 二进制保护绕过破解
- `code-obfuscation-deobfuscation` — 代码混淆与反混淆
- `linux-security-bypass` — Linux安全机制绕过
- `macos-security-bypass` — macOS安全机制绕过
- `windows-av-evasion` — Windows杀软免杀规避

选定后完整读取 `../../_modules/<MODULE_ID>/SKILL.md` 再执行。
