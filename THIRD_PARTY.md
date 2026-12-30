# 电影工坊第三方组件说明

电影工坊自有代码采用 GPL-3.0，许可全文见 LICENSE。macOS 客户端调用系统自带的 OpenSSH、rsync 和钥匙串服务。以下项目在用户的 Linux 环境独立安装。发行版不附带模型权重、用户图片或私人工作流。

| 组件 | 来源和版本 | 许可与使用 |
| --- | --- | --- |
| ComfyUI | [固定提交](https://github.com/Comfy-Org/ComfyUI/tree/b1236404b5548be324833da7504bf4152eface82) | GPL-3.0，安装器获取上游代码，扩展位于 server/model_center/filmstudio |
| 工作流模板 | [comfyui-workflow-templates-json](https://pypi.org/project/comfyui-workflow-templates-json/0.1.168/) | MIT，运行时从已安装的模板生成画布，保留上游许可 |
| Diffusers | [0.44.0](https://github.com/huggingface/diffusers) | Apache-2.0，按包摘要校验后独立安装 |
| PyTorch | [2.7.1](https://github.com/pytorch/pytorch) | BSD 风格许可，CUDA 库适用各自 NVIDIA 条款 |
| uv | [0.12.9](https://github.com/astral-sh/uv) | MIT 或 Apache-2.0，用于准备独立 Python 环境 |

其余依赖见 server/scripts/requirements.lock。模型使用权限由原发布方规定，下载前请核对 Wan、MiniMax H3 及各组件的模型卡和许可。程序的开源许可不授予模型、素材或商标的额外使用权。
