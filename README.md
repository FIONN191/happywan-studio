# Qianwen Multimodal Studio

面向千问 AI 平台 **Token Plan（BYOK）** 的视频与图像全模型暗黑工作台，同时提供 **Cloudflare Workers 网页版** 与 **macOS 原生桌面端（Swift + WKWebView）**，内置官方移动端千问 App 扫码登录、官方实时 Credits 余额同步与 GitHub Releases 自动推送更新。

- 在线体验：https://happywan-studio.happywan-studio.workers.dev/

## 核心特性

- **视频 & 图像全模型支持**：
  - 视频：`happywan`、`happywan-prime`、`wan3.0-video`、`wan3.0-video-prime`、`happyhorse-1.1-r2v`、`happyhorse-1.1-i2v`、`happyhorse-1.1-t2v`
  - 图像：`qwen-image-3.0-pro`、`wan2.7-image-pro`、`wan2.7-image`
- **Higgsfield 风格工作流**：支持 `@image1` / `@video1` / `@audio1` 实时高亮绑定、按当前模型自动映射引用占位符、本地素材库（IndexedDB）、本地视频临时公网中转、按 `task_id` 找回 24h 任务与实时运行计时器。
- **移动端千问 App 扫码登录 + 官方实时余额**：
  - 走千问官方 OAuth Device Flow + PKCE（`t.qianwenai.com`），本地生成 SVG 二维码（不外传 `auth_token`），桌面端支持一键唤起应用内原生官方扫码窗（千问 App / 支付宝 / 淘宝扫码）。
  - 登录后自动直连 `cli.qianwenai.com` + `cs-data.qianwenai.com` 拉取实时精确 Credits 余额，并结合官方单价实时计算当前参数“本次预估消耗”与“还可生成约 N 次”。
- **macOS 桌面端自动更新**：启动自动检查 GitHub Releases 最新版本，检测到新版本后顶部自动提示，支持一键下载 `.dmg` 原地替换并重启，保留本地 `IndexedDB` 历史、素材库与 Key 配置。
- **纯 BYOK 隐私安全**：用户的 `sk-sp-` Key 与登录凭证仅存于本地浏览器 / WebKit 存储，服务端代理不落盘任何密钥。

## 快速使用

### 1. macOS 桌面端（支持自动更新）
前往本仓库 **Releases** 页面下载 `Qianwen-Multimodal-Studio-macOS.dmg`，拖入 `Applications` 后打开。

本地从源码编译打包：
```bash
bash desktop/build_mac.sh
```
产物位于 `dist/Qianwen Multimodal Studio.app` 与 `dist/Qianwen-Multimodal-Studio-macOS.dmg`。

### 2. 部署到自己的 Cloudflare Workers
```bash
npm install
npx wrangler deploy
```

### 3. 发版与自动推送更新
推送 `v*` 标签会自动触发 `.github/workflows/release-mac.yml` 编译 macOS `.dmg` 并发布 GitHub Release；也可在本地一键发版（同时更新版本号、部署 Workers、推送标签并上传 `.dmg`）：
```bash
bash scripts/release.sh 1.0.1 "更新说明"
```
桌面端下次打开（或点击右上角版本/更新按钮）即可收到更新推送并一键自动升级。
