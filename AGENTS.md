# OhMyShot 本地须知

## 测试与交付

- 先在真实 Mac 上运行与改动匹配的自动化测试。涉及 ScreenCaptureKit、窗口及显示器的实际表现时，另做本机验证。从 Command Line Tools 切换到完整 Xcode 时，为命令指定 `DEVELOPER_DIR`。
- 本次构建、测试日志、截图和中间产物放在独立临时目录。测试结束后及时清理本次生成的文件，保留回归测试源码、用户文件和已有缓存。
- 本机自动化验证通过并清理后，用 `zhangraytk/OhMyShot` fork 的 **Test Build** 提供手测 ZIP，禁止使用正式 Release workflow 交付手测包。首次将包含该 workflow 的提交推到 fork 的 `codex/capture-test` 或 `codex/capture-test-*` 分支即可触发，无需修改默认分支。默认分支已有该 workflow 时，也可在 Actions 中手动运行并选择测试分支。[GitHub 触发规则](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows)
- 从成功运行的 **Artifacts** 直接下载 ZIP，解压后将 `OhMyShot Test.app` 拖到「应用程序」。测试包使用 Release 编译优化、独立的 bundle ID 和 URL scheme，且关闭 Sparkle 更新。只使用 ad-hoc 签名，无 Developer ID 签名或公证。首次打开受 Gatekeeper 拦截时，可在确认产物来自预期提交后，从「系统设置 → 隐私与安全性」选择「仍要打开」，并为测试版授予屏幕录制权限。
- 测试构建关闭 Hardened Runtime，让同为 ad-hoc 签名的主程序和 Sparkle 可以一起加载。上传前执行解压后的程序，验证它能通过 `dyld` 并运行到应用入口。正式发行仍使用现有签名与公证流程。
