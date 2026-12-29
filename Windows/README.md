# OKut for Windows

Windows 10 / 11 x64 桌面预览版。安装包与便携版均未签名。下载后可在 PowerShell 中执行 `Get-FileHash .\OKut-Windows-x64-Setup.exe`，将 SHA-256 与发布页提供的 `SHA256SUMS.txt` 比对。

## 安装与卸载

- 运行 `OKut-Windows-x64-Setup.exe`。安装器提供简体中文和英文，默认安装到当前用户的 `%LOCALAPPDATA%\Programs\OKut`，可从开始菜单打开。通过 Windows「设置 → 应用」卸载。请把项目放在独立的工作目录。
- 导入、预览和导出需要 FFmpeg 与 ffprobe。默认选项会从 [GyanD 的 GitHub 发布页](https://github.com/GyanD/codexffmpeg/releases/tag/9.1) 下载约 35 MB 的 FFmpeg 9.1 Essentials，核对 SHA-256 后解压到程序内的 `tools` 目录，不更改系统 PATH。
- 如果已有可用的 FFmpeg 和 ffprobe，安装时可取消勾选下载选项。下载受限时可先用 `winget install --id Gyan.FFmpeg -e` 安装，再重新打开终端和 OKut。离线安装时，请提前准备这两个工具并将其所在的 `bin` 目录添加到 PATH。
- 便携版 `OKut-Windows-x64.zip` 使用 PATH 中的 FFmpeg。完整解压后运行 `OKut.exe`，保留同目录下的 `_internal` 文件夹。

## 从源码运行

在仓库根目录使用 64 位 Python 3.12 或 3.13，执行以下 PowerShell 命令。

```powershell
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r Windows/requirements.txt
.\.venv\Scripts\python.exe Windows/main.py
```

## 测试和打包

```powershell
$env:QT_QPA_PLATFORM = "offscreen"
.\.venv\Scripts\python.exe -m unittest discover -s Windows/tests -t Windows -v
.\Windows\build.ps1
```

构建脚本创建独立环境，安装 PyInstaller，获取并校验翻译和许可文件，运行测试并验证成品。使用前需在 PATH 准备好 FFmpeg 和 ffprobe。生成的便携版位于 `dist/windows/OKut-Windows-x64.zip`。安装 [Inno Setup 6.7 或更高版本](https://jrsoftware.org/inno-setup) 后运行 `.\Windows\build.ps1 -Installer` 可同时生成安装器和校验文件。

GitHub Actions 的 Windows editor 工作流在 Windows Server 2022 上构建，再由一台独立的 Windows Server 2025 虚拟机验证校验值、安装、启动、媒体导出、卸载和便携版。测试同时覆盖默认下载与使用现有 FFmpeg 两种模式。可从工作流的 `OKut-Windows-x64` 构建产物下载这三个文件。

## 剪辑与保存

- 拖入文件或文件夹，首次导入时第一个素材自动上轨。双击后续素材可追加，也可以放在播放头位置。视频与原声分轨并关联。用「编辑」切换关联和吸附、合拢主轨空白或生成复合片段。
- 在素材库按类型筛选，输入文件或文件夹名搜索。「AI 与音效 → 导入音效」将音频单独归类，生成 AI 视频时可以授权使用库中的音效。
- 拖动时间线上的片段可移动，拖动边缘可裁切。按住 Ctrl 点选多个片段，或从空白处拖出选框，即可成组移动。使用 Ctrl+C / Ctrl+V 复制和粘贴。点标尺定位，左右键逐帧移动，空格播放或暂停，F11 切换全屏。首次播放及编辑后的第一次播放需要先渲染预览缓存。
- 暂停预览并选中当前帧上的视频、图片或文字，拖动画面中的选框可移动，拖动右下角可缩放。松开鼠标后可用 Ctrl+Z 一次撤销。
- Ctrl+B 分割当前片段，选区没有穿过播放头时会分割穿过该位置的各轨片段。Delete 删除，Ctrl+Z 撤销，Ctrl+Y 重做。「快捷键」可更改常用按键。
- Ctrl+T 插入字幕。在检查器改文字、音量和时间后点「应用修改」。选中片段，点「画面与声音」调整变速、淡入淡出、几何变换、蒙版、抠像、调色、LUT 和关键帧。顶部画布按钮可设置宽高和帧率。
- Ctrl+S 保存。建议每个项目用独立文件夹，命名为 `OKut.json`。程序会引用原素材，不会自动复制。放在项目内的「素材」「录屏」「录音」「复合片段」「AI视频」等目录可使用相对路径。跨系统转移请复制整个项目，遇到离线文件时选中素材并点「重新链接」。
- 「录制」可录麦克风、窗口或显示器，开始前选择设备并确认。屏幕录制可选择麦克风，不捕获系统回放音频。成片保存到项目内再上轨。
- Ctrl+E 导出 H.264 MP4。「导出」菜单还支持 H.265、剪映专业版工程及供达芬奇使用的 FCPXML。导出工程可选择将复杂画面效果渲染为带透明通道的 ProRes 4444 图层，同时保留原素材。

## 口播和字幕

可以直接导入和导出 UTF-8 SRT，也可在「智能剪口播」中使用 SRT 按句筛选。用「按稿校正字幕」核对已匹配文字的标点和大小写。选中文字后用「统一字幕样式」将样式应用到识别和导入的字幕。需要逐字识别时，使用带有 `faster-whisper` 的 Python 环境和已下载的多语言模型。可用以下命令单独准备运行环境。

```powershell
python -m venv .venv-speech
.\.venv-speech\Scripts\python.exe -m pip install faster-whisper
```

在识别窗口选择 `.venv-speech\Scripts\python.exe` 和包含 `model.bin`、`tokenizer.json`、`config.json` 的模型目录，也可设置 `OKUT_SPEECH_PYTHON` 和 `OKUT_SPEECH_MODEL`。识别复用原项目的离线中文脚本。可对选中片段及其关联音视频或整条时间线操作。参考稿匹配由本地文字比对完成，请核对保留范围再应用。

## AI 与音效

基础剪辑和本地音效合成不需要账号或额外安装 Python。用「AI 与音效 → 管理 AI 片段」保存标题、提示词和起止帧。边界齐全的片段显示为占位，生成后可再次选择并替换画面和配套音效。

剪辑助手和 AI 视频复用原项目的 Python 脚本。打包版使用本机 Python，找不到时将 `OKUT_PYTHON` 指向可信的 `python.exe`。视频生成需安装并登录 Codex，确保本机的 `codex.exe`、FFmpeg 和 ffprobe 可用。生成任务在独立临时目录运行，采用工作区写入权限。使用前请检查提示词，确认允许执行本地命令。

「模型配置」可选择本机 Codex、OpenAI、DeepSeek 或兼容 Responses API 的 HTTPS 服务。窗口中输入的新配置仅保存在内存。剪辑助手会发送问题、时间线描述、字幕、参考稿等信息。审片需另外选择允许模型查看的视频，提供抽样画面。AI 视频可选择是否提供参考片段。使用付费模型前请核对服务商和费用。音效也可以单独在本机合成。

## 本地 MCP

在客户端配置标准输入输出进程。使用源码环境的 Python 启动，传入现有项目文件的绝对路径。

```powershell
.\.venv\Scripts\python.exe Windows/main.py --mcp "D:\Projects\Demo\OKut.json"
```

可用 `tools/list` 查看工具及参数，以 `get_project` 取得 `projectId` 和 `revision`。写入时用 `expectedRevision` 提交该版本，`batch_edit` 最多接受 100 条编辑。新导入的素材须在项目目录下。MCP 直接修改已保存的文件，编辑器保存时会检查外部修改。先保存界面中的改动，完成 MCP 操作后重开草稿查看结果。

## 兼容范围

这是独立的 Qt 桌面实现。草稿读写使用 OKutCore 的 60,000 刻度时钟、UUID 和分轨结构。可编辑的画面、声音和字幕会按 Windows 字体与 FFmpeg 滤镜重新渲染，关键帧插值、曲线变速、调色、蒙版及字体外观可能与 Mac 有差异。涉及高级效果、语音编辑历史、外部素材和 AI 占位的旧项目，请使用副本并检查预览及导出。

Windows 版暂不提供 macOS 自动更新、Apple 授权流程、触控板专用手势、后台模拟键鼠录制或完整的实时 MCP 会话。剪映和达芬奇的工程导出已经过结构及素材测试，仍需在目标软件版本中核对。设备录制依赖可用的 Windows 驱动和隐私设置。

## 依赖

界面使用 [Qt for Python / PySide6](https://www.qt.io/qt-for-python)，LUT 编解码使用 [lzfse](https://pypi.org/project/lzfse/)。保留程序目录中的动态库和许可文件。FFmpeg 需包含 libx264，使用 HEVC 时还需 libx265。项目源码及音效作者信息见仓库的 [MIT 许可](../LICENSE) 和 [音效许可](../视觉生成技能/procedural-sfx/LICENSE)。
