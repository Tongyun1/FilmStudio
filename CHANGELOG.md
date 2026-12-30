# 电影工坊 1.6.0

首个开源版本，包含 macOS 客户端与配套 Linux 服务端。自有代码采用 GPL-3.0。

- 从 Mac 选择 NVIDIA 显卡、模型与组件，通过 SSH 部署并打开 ComfyUI 画布。
- 支持 Wan 2.2 TI2V 5B 与 MiniMax H3 工作流，按可用显存和硬件能力选择推理方案。
- 在模型中心检查工作流依赖、管理下载与校验。生成的成片可自动同步至 Mac。
- 客户端检查 GitHub 正式版本，用户手动下载更新。Linux 升级在工作台和下载队列空闲时进行。

## 安装前请确认

- 下载 FilmStudio-1.6.0-macOS.zip。Apple Silicon 和 Intel 共用一个安装包，最低 macOS 14。Intel 已检查双架构文件与签名，尚未在实机上运行。
- 应用采用本地签名，未经 Apple 公证。请按 README 核验发行签名与文件摘要后再打开。
- 需要自备 Linux x86_64 服务器、NVIDIA 驱动及 SSH 密钥。模型权重按需下载，许可由模型发布方规定。
