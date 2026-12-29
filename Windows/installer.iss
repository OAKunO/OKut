; Build with Windows/build.ps1 -Installer and Inno Setup 6.7 or later.
#include "..\.build\windows-meta\version.iss"
[Setup]
AppId=OKut.Windows.Community.x64
AppName=OKut
AppVersion={#ProductVersion}
AppVerName=OKut {#ProductVersion} (Windows x64)
AppPublisher=OKut Windows contributors
VersionInfoVersion={#FileVersion}
VersionInfoProductVersion={#FileVersion}
VersionInfoProductName=OKut
VersionInfoDescription=OKut for Windows (community preview)
DefaultDirName={localappdata}\Programs\OKut
DisableDirPage=no
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
SetupIconFile=..\.build\windows-meta\OKut.ico
UninstallDisplayIcon={app}\OKut.exe
OutputDir=..\dist\windows
OutputBaseFilename=OKut-Windows-x64-Setup
WizardStyle=modern
Compression=lzma2/normal
SolidCompression=yes
ArchiveExtraction=enhanced
CloseApplications=yes
RestartApplications=no
ShowLanguageDialog=auto

[Languages]
Name: "zh"; MessagesFile: "..\.build\windows-meta\ChineseSimplified.isl"
Name: "en"; MessagesFile: "compiler:Default.isl"

[CustomMessages]
zh.FFmpeg=为 OKut 下载 FFmpeg 9.1 和 ffprobe（约 35 MB，来自 GyanD 的 GitHub 发布页）
zh.MediaTools=导入、预览和导出需要以下工具。如果已在 PATH 中安装，可取消勾选。
en.FFmpeg=Download FFmpeg 9.1 and ffprobe for OKut (35 MB from GyanD on GitHub)
en.MediaTools=Required for import, preview and export. Uncheck if already installed on PATH.

[Tasks]
Name: "ffmpeg"; Description: "{cm:FFmpeg}"; GroupDescription: "{cm:MediaTools}"
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "..\dist\windows\OKut\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs
; Install the complete upstream archive privately with its license. Never change system PATH.
Source: "https://github.com/GyanD/codexffmpeg/releases/download/9.1/ffmpeg-9.1-essentials_build.7z"; \
  DestName: "ffmpeg-9.1-essentials_build.7z"; DestDir: "{app}\tools"; Tasks: ffmpeg; \
  Hash: "835b9a733445ba7a56a37a26cf7bde84e2f3ce7da2a8ec984276bb2abb1b922c"; \
  ExternalSize: 36671021; Flags: external download extractarchive recursesubdirs ignoreversion

[Icons]
Name: "{userprograms}\OKut"; Filename: "{app}\OKut.exe"; WorkingDir: "{app}"
Name: "{userdesktop}\OKut"; Filename: "{app}\OKut.exe"; WorkingDir: "{app}"; Tasks: desktopicon

[Run]
Filename: "{app}\OKut.exe"; Description: "{cm:LaunchProgram,OKut}"; Flags: nowait postinstall skipifsilent
