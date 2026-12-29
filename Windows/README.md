# OKut for Windows

Windows 10 / 11 x64 桌面预览版。需要 FFmpeg 和 ffprobe，使用 `winget install --id Gyan.FFmpeg -e` 安装后，请重开终端。解压整个构建目录并运行 `OKut.exe`。本构建未签名，仅从可信来源获取。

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

构建脚本创建独立环境，安装 PyInstaller，运行测试，生成程序并验证启动。完整压缩包位于 `dist/windows/OKut-Windows-x64.zip`。在 GitHub Actions 的 Windows editor 工作流中也可以下载整个程序文件夹。FFmpeg 由用户另行安装，便于选择编码器和更新版本。
