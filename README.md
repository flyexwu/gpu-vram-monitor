# GPU VRAM Monitor

原生 macOS 菜单栏与桌面悬浮窗显存监测工具，专为监控 AMD 显卡（如 RX 580）在 macOS 下的 Orphan VRAM（孤立/可复用显存）、Free VRAM、In-use VRAM 以及内核 `AMD ERROR` 数量而设计。

## 功能特性
- **菜单栏常驻**：实时显示 `GPU <Orphan>/<Free>G E<累计错误>`，当空闲显存低于 `500 MB` 或最近 60 秒有新增错误时自动标红警示。
- **桌面悬浮窗**：
  - 采用固定深色卡片设计（兼容系统浅色/深色模式，且不使用 `NSVisualEffectView` 毛玻璃，避免 WindowServer 反复分配额外显存）。
  - 内置纯 `CALayer` 分段显存条（蓝色=已用 In-use、橙色=孤立 Orphan、灰色=空闲 Free），直观查看显存占用比例。
  - 默认普通桌面窗口层级，支持菜单切换 **悬浮窗始终置顶**。
  - 支持鼠标任意拖动、右下角拖动缩放及菜单快速放大/缩小/重置，位置和大小自动记忆。
- **精准统计内核 `AMD ERROR`**：
  - 通过内核 `sysctl (KERN_BOOTTIME)` 获取真实开机时间，不受系统休眠唤醒影响。
  - 启动时异步统计自本次开机以来的 `kernel` + `AMD ERROR` + `AMDRadeonX`（兼容 X4000 / X5000 / X6000 系列）错误数、最后报错时间与最近 60 秒滑窗，随后通过 `log stream` 实时增量更新。
- **更多实用选项**：
  - 菜单栏支持切换刷新频率（`2 秒 / 5 秒 / 10 秒`）、**复制诊断摘要** 与 **重新统计内核日志**。
  - 支持 `--once` 命令行参数输出当前显存与错误统计 JSON。

---

## 快速安装

### 方式一：下载预编译版本（推荐）
1. 前往 [Releases](https://github.com/flyexwu/gpu-vram-monitor/releases) 下载 `GPUVRAMMonitor-v1.1.0-macOS.zip`（建议核对 `SHA256SUMS.txt`）。
2. 解压后将 `GPU VRAM Monitor.app` 拖入 `/Applications` 目录运行。
3. 本工具使用本地 Ad-hoc 签名；若首次打开遇 Gatekeeper 安全拦截提示，可运行以下命令移除隔离属性：
   ```bash
   xattr -cr "/Applications/GPU VRAM Monitor.app"
   ```

### 方式二：从源码编译
环境要求：macOS 12.0+，已安装 Xcode Command Line Tools。

```bash
git clone https://github.com/flyexwu/gpu-vram-monitor.git
cd gpu-vram-monitor
chmod +x build.sh
./build.sh
```
编译产物将生成在 `./build/GPU VRAM Monitor.app`。

---

## 命令行诊断模式
```bash
# 输出一次当前显存与本次开机累计 AMD ERROR 统计（JSON 格式）
"/Applications/GPU VRAM Monitor.app/Contents/MacOS/GPUVRAMMonitor" --once
```

---

## 注意事项
- 工具仅做只读监测与可视化展示，不会修改显存或干预显卡驱动。
- 若需开机自启，可在 macOS **系统设置 (System Settings)** → **通用 (General)** → **登录项 (Login Items)** 中添加 `GPU VRAM Monitor.app`。

## 开源协议
本项目基于 [MIT License](LICENSE) 开源。
