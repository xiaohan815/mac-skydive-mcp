# mac-skydive-mcp

纯 Swift 零外部依赖的原生 macOS 极速桌面操控 MCP Server，完全基于 Apple 公开系统框架实现，可直接接入 Antigravity、Claude Code、Codex、Cursor 等任意支持 MCP 的 AI 客户端。

## 核心特性

- **零冷启动热帧采图（`ScreenCaptureKit`）**：常驻 `SCStream` 零拷贝保存最新 `CVPixelBuffer`，32×18 亮度网格亚毫秒变化检测，调用 `skydive_observe` 仅需 **~8–20 ms** 输出缩放 JPEG（默认 1280px 宽，支持局部高分裁剪 `crop`）。
- **动作 + 过期帧围栏 + 目标焦点围栏 + 结果校验（`skydive_act`）**：
  - 支持单个动作或**批量动作链 `actions`**，消除多余 LLM 往返；
  - 支持 `expected_frame_id` **过期帧围栏** 与 `expected_app` **目标焦点围栏**（每步动作前严格校验当前前台应用，防误输错窗口）；
  - 支持 `verify_changed` 与 `verify_text`，明确区分“动作已发出（`dispatched`）”与“任务结果已生效（`verified`）”；
  - 动作执行后自动监听 `SCStream` 变帧并稳定返回最新画面，将传统 `click → wait → screenshot` **3 轮压缩为 1 轮**。
- **图像像素坐标直通**：默认坐标与返回图片像素 1:1 对齐（自动处理 Retina 缩放与局部裁剪偏移），杜绝 2× 坐标偏移错误。
- **双输入引擎 + 95/95 物理键码缓存 + 无损中文粘贴**：`CGEvent`（0.5 ms 键间延迟）+ 可选 `IOHIDPostEvent`（`IOHIDSystem`），基于 `TISCopyCurrentASCIICapableKeyboardLayoutInputSource` + `UCKeyTranslate` 构建并缓存键码表（监听 `kTISNotifySelectedKeyboardInputSourceChanged` 自动刷新），中文拼音输入法下 95/95 可打印 ASCII 全覆盖（可运行 `--self-test-keymap` 自测）；另支持无损恢复原剪贴板的 `paste_text`。
- **人类绝对优先保护（Shared Control）**：后台被动 `CGEventTap` 通过 `eventSourceUserData` 魔法标记区分人类与 AI 事件——人类一动键鼠立刻触发静默期退让；**600 ms 内双击 `Escape` 紧急急停**并释放所有修饰键；默认拦截密码管理器与 `IsSecureEventInputEnabled()` 状态。
- **明确任务生命周期 + 零焦点抢占原生悬浮视觉 HUD（`skydive_begin` / `skydive_finish` / `skydive_cancel` + `OverlayHUD`）**：
  - 显式任务会话：`skydive_begin` 开启任务并点亮屏幕四边柔光边框与顶部毛玻璃状态胶囊；执行操作时为🔵蓝色边框，AI 思考/等待下一步时为🟣紫色呼吸态并实时显示已等待秒数（**不会因思考超时而提前隐藏边框误导用户**）；
  - 任务结束调用 `skydive_finish`（或中止调用 `skydive_cancel` / 双击 `Esc` 急停）后，**立刻熄灭屏幕边框**并弹出✅绿色完成提示（附轻柔系统提示音）明确交还控制权；
  - 点击坐标自动触发扩散涟漪；所有浮窗完全鼠标穿透、绝不抢焦点，且通过 `NSWindow.sharingType = .none` 在 WindowServer 合成层**自动从 AI 截屏画面中隐身**。
- **运行版本与状态自检（`skydive_status` / `skydive_doctor`）**：返回运行中的版本号、PID、可执行文件路径、启动时间、当前任务会话状态与权限诊断结果。
- **按需 `AXUIElement` 语义树（`skydive_inspect_ui`）**：主循环走纯视觉保证速度，需要精准元素结构时按需读取（自动开启 `AXManualAccessibility` 暴露 Chrome/Electron 节点，并把元素中心投影到图像像素坐标）。

## 构建

```bash
cd /path/to/mac-skydive-mcp
swift build -c release
```

编译产物位于：`.build/release/mac-skydive-mcp`

## 接入 Antigravity

在 `~/.gemini/config/mcp_config.json` 的 `mcpServers` 中加入：

```json
{
  "mcpServers": {
    "mac-skydive": {
      "command": "/path/to/mac-skydive-mcp/.build/release/mac-skydive-mcp",
      "args": []
    }
  }
}
```

## 权限要求（macOS 系统设置 → 隐私与安全性）

为运行它的宿主应用（例如 **Antigravity** 或 **终端**）授予以下权限：
1. **屏幕与系统音频录制（Screen Recording）**：必需，用于 `ScreenCaptureKit` 热帧采集。
2. **辅助功能（Accessibility）**：必需，用于 `CGEvent`/`IOHIDPostEvent` 键鼠注入与 `AXUIElement` 检查。
3. **输入监控（Input Monitoring）**：推荐，用于 `CGEventTap` 检测人类物理输入抢占与双击 `Esc` 急停。

可在接入后直接调用 `skydive_doctor` 一键体检所有权限状态。
