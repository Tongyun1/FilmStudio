# 电影工坊

从 Mac 管理自己的 Linux GPU 服务器。选择显卡、工作流与模型组件，在 ComfyUI 编辑画布，生成的成片自动同步到 Mac。推理在 Linux 上运行。

## 安装

1. 在 [Releases](https://github.com/Tongyun1/FilmStudio/releases) 下载 `FilmStudio-1.8.0-macOS.zip`。请按下文核对签名和 SHA-256，解压后将应用移到个人「应用程序」目录。Apple Silicon 与 Intel 共用同一安装包，最低 macOS 14。
2. 应用采用本地签名，未获 Apple 公证。首次启动或升级可能被 macOS 拦截。仅在确认来源和校验结果后，按 [Apple 的说明](https://support.apple.com/zh-cn/102445) 在「隐私与安全性」中选择「仍要打开」。不要关闭系统安全防护。
3. 点击服务器名称或设置，选择密码、私钥或 SSH Config。首次连接请向管理员核对 SSH 主机指纹。在「Linux 部署路径」设置两个必填目录，点「保存并部署」，核对服务器和路径后点「确认并部署」。中断后点「重连」，复用已完成的下载和安装。主机密钥发生变化时停止连接，核实原因后再更新信任记录。
4. 选择空闲显卡和模型组件。程序会提示需要下载的权重及大小，采用国内镜像优先、禁用环境代理、校验摘要的策略。选择图生视频时请自己上传首帧。生成后在「成片库」选择同步位置。删除成片会同时移动远端及本地文件到各自回收位置。

## Linux 部署路径

新服务器的两项路径均留空，示例仅作提示。每个 SSH 目标首次部署必须确认一次。确认后重连和升级会沿用选择。只点「测试连接」或「读取已有路径」不会安装服务。

| 必填项 | 示例 | 内容 |
| --- | --- | --- |
| 程序目录 | `~/.local/share/filmstudio` 或 `/mnt/ssd/filmstudio` | ComfyUI、独立 Python 环境、当前与回退版本 |
| 数据目录 | `/mnt/storage/filmstudio` | 模型、素材、用户工作流、输出、临时文件与模型下载缓存 |

- 使用 Linux 绝对路径或 `~/` 开头的路径，支持中文、数字、内部空格、点、下划线和短横线。不要在末尾加斜杠。请使用独立目录，也可把数据放在程序目录下的 `data`。Mac 成片同步位置另设。
- 请选择自己有权创建的专用目录或空目录，确认数据盘已挂载。程序目录须归登录用户所有，其他用户不可写。已有数据目录应包含 `models` 和 `output`。程序目录至少预留 18 GiB，模型和视频另计。
- **从 1.7 或更早的受管版本升级**时，在设置中点「读取已有路径」，核对后保存并确认。一个 Linux 账号对应一套安装。路径与原安装不符时会中止，不自动搬移模型或成片，也不创建第二套服务。
- 自定义程序目录时，`~/.local/share/filmstudio` 是指向它的固定入口。程序目录的 `data` 指向所选数据目录或直接存放数据。队列、面板日志和通信套接字仍在 `~/.local/state/comfy-studio`，uv 工具也可能使用主目录下的缓存和 Python 解释器。

## 服务器管理

- 在左侧添加或切换服务器。每个目标各自保存主机信任、成片目录和同步记录。切换前请保存并关闭旧画布。断开 Mac 不会停止远程任务。点「测试连接」仅检查 SSH 登录，保存并部署会重新认证。
- 密码模式下，在 SSH 弹窗输入登录密码。标准密码提示可选择存入 Mac 登录钥匙串。密码更改后可点「忘记已存密码」。验证码、跳板机和交互式认证需按提示单独输入。
- 私钥模式可从 ~/.ssh 选择或浏览文件。已支持密码登录的账号可选「配置免密登录」。确认后会在 Mac 上生成或复用专用的无口令 Ed25519 私钥，向该账号的 ~/.ssh/authorized_keys 追加公钥并验证。请妥善保护本机账户。移除配置不会删除密钥或撤销远端授权。
- SSH Config 模式可选 ~/.ssh/config 中的 Host，也可手动填写别名，支持 ProxyJump。只使用可信配置。电影工坊管理自己的主机指纹与转发端口，独立于用户定义的转发规则。
- 从剪贴板导入可用 `ssh -p 2222 user@example.org`、`ssh -i ~/.ssh/id_ed25519 user@example.org` 或 `ssh my-host`。只解析简单参数，不执行粘贴的命令。复杂设置请使用 SSH Config。

## 运行要求

Linux x86_64 服务器需要可用的 SSH 登录方式和转发权限、可用的 NVIDIA 驱动、可写的主目录、足够的磁盘空间及直连网络。基础工具包括 bash、curl、tar、GNU coreutils、flock、git、rsync、tmux 和 nvidia-smi。引导需要 Python 3.8+ 或 unzip，系统 Python 仅用于引导，推理使用独立的 Python 3.12。安装器不会更换系统驱动。运行环境预留至少 18 GiB，模型、视频、下载缓存和回退版本另计。多卡还需 NCCL、足够的共享内存及系统内存。GitHub、Python 发行站点或指定镜像不可达时，首次部署可能失败。

已在 RTX 3090 24 GiB 上验证过视频生成。1.8.0 在 Apple Silicon 上构建，Intel 仅做了架构与签名检查。其他型号需按驱动、计算能力、可用显存和实际工作流验证。显卡空闲不代表所有模型均可运行。低显存模式可能降低速度，改变分辨率、帧数或节点仍可能导致显存不足。多卡显存不能直接相加。H3 的 Diffusers 路径仅支持适配的剪枝 FP8 权重，请关闭 turbo_mode。自定义模型补丁请优先验证原生模式。

## 升级和恢复

Mac 仅提醒正式版本。退出电影工坊、替换应用并重新打开。按上文确认路径后，Mac 通过 SSH 上传匹配的服务端。保留已打开的工作台和下载任务，空闲后重连以完成升级。健康检查失败时自动恢复上一版。版本不兼容时请安装匹配版本。勿直接覆盖运行目录。

- 从未受管的 1.4 迁移时，请先备份工作流与数据。把程序目录下的 `legacy` 软链接指向原安装目录，并在设置中明确填写原数据目录。
- 排障时查看 `~/.local/share/filmstudio/install.log` 与 `~/.local/state/comfy-studio/panel-v2.log`。管理员可在无任务时用 `python3 ~/.local/share/filmstudio/current/install.py --rollback` 恢复上一个受管版本，再使用匹配的 Mac 端。首次从 1.4 迁移时可返回原 1.4 应用与原服务。
- 请自行备份模型、工作流和成片。程序回退不恢复已删除的数据。

## 核验与构建

请从可信渠道核实 release-public.pem 文件的 SHA-256 指纹（首发为 `77107c48a62bed5fb124780068f03532cfd7885070160ed15d25aeeff415cd58`）。在发行文件所在目录通过 OpenSSL 3 校验签名，再校验文件摘要。

```sh
shasum -a 256 release-public.pem
openssl pkeyutl -verify -pubin -inkey release-public.pem -rawin -in SHA256SUMS -sigfile SHA256SUMS.sig
shasum -a 256 -c SHA256SUMS
```

从公开版本标签检出源码。在安装 Xcode 命令行工具和 Python 3.9 或更高版本的 Mac 上运行以下命令。

```sh
python3 -m unittest discover -s tests
bash macos/Tests/run.sh --render
bash macos/build-install.sh --build-only
```

安装器在每个新版 Linux 环境中自动运行模型、模板、显存和成片回收测试。编译的应用含 Linux 源码包。文件摘要和签名用于验证发行包，独立编译的本地签名与官方构建可能不同。

自有代码使用 [GPL-3.0](LICENSE)。第三方依赖和模型权重适用各自条款，见 [第三方组件说明](THIRD_PARTY.md)。
