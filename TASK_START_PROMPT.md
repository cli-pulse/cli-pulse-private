# CLI Pulse Task Start Prompt

Use this prompt when you start a new task with Claude, Codex or another AI.

```md
先不要直接改代码，先做这 4 步：

1. 阅读仓库根目录的 AGENTS.md、README.md、BRANCHING.md。
2. 查看当前状态：
   git fetch origin
   git branch --show-current
   git status --short --branch
3. 判断这次任务在哪里做：
   - 和当前分支是同一件事：继续用当前分支
   - 新功能、新 bug、新 provider、新集成：从 origin/main 新开一个任务名分支（最好用单独的 worktree）
   - 发版（版本号、release notes、商店文案）：用 release 分支；main 上已有还不能发的改动时，从 release-X.Y.x 做 hotfix
   - 网站、隐私页、条款页：在 cli-pulse/cli-pulse 仓库里改，不在这里
   - 拿不准时，新开分支
4. 先用这个格式告诉我你的决定，再开始：
   - Current branch:
   - Task classification:
   - Branch decision:
   - Why:

另外：
- 这个仓库（cli-pulse-private）是公开的：分支、提交信息、PR 任何人都能看到。不要写入密钥、内部文档、用户数量或真实账户的数据；内部材料放 cli-pulse-internal。
- 不要直接在 main 上开发，也不要在本地合并后推 main：走 PR，等 gate 通过。
- 想让 CI 跑这个分支：开一个 draft PR。
- 如果 origin/main 还缺这次任务需要的改动，先告诉我缺哪些分支或提交，再决定从哪里开分支。
```
