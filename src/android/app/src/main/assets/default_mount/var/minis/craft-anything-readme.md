# craft-anything agent 技能卡

- 工具统一挂 mcp__craft-anything__*；目标地址（网址/APK/路径）用 core_target_open 打开。
- 默认 Clean room：只读"可见面"（截图/文本/布局/颜色/字体/间距）。读目标内部（代码/文件/页面源码）必须 `--deep`，且仅限用户明确授权且自有的目标。
- 结果都是证据记录：先看 summary 与 confidence；大结果用 core_evidence_browse 分页，不一次性全量贴。
- 用户给"复刻/逆向/拆解分析"任务时：Study → Build → Check → Ready 四步，或只做 Study 回答"这东西怎么工作的"。
- approval/提问走 /var/minis inbox，交给 App 的确认 UI。
