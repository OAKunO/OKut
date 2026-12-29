# OKut for Windows · Third-party notices

OKut is distributed under the MIT license. See LICENSE and LICENSE.procedural-sfx
for the application and sound recipes. Each third-party component retains its
own terms. The accompanying source tree contains the application, tests, build
commands, installer script and version pins.

* CPython is distributed under the Python Software Foundation license and the
  additional notices in licenses/Python.txt. Source at https://www.python.org/downloads/source/
* PyInstaller 6.16.0 provides the bootloader. Its license and exception for
  bundled applications are in licenses/PyInstaller.txt. Source at
  https://github.com/pyinstaller/pyinstaller/tree/v6.16.0
* Qt, PySide6 and Shiboken6 6.9.3 are dynamically loaded under GNU LGPL v3.
  Copyright The Qt Company Ltd. and contributors. See licenses/LGPL-3.0-only.txt
  and licenses/GPL-3.0-only.txt. You can replace the libraries under
  _internal/PySide6 and _internal/shiboken6 with compatible builds and debug
  your modifications. Keep a backup when replacing files.
  Qt sources at https://download.qt.io/archive/qt/6.9/6.9.3/submodules/
  and Qt for Python sources at https://code.qt.io/cgit/pyside/pyside-setup.git/tree/?h=v6.9.3
  with license details at https://doc.qt.io/qtforpython-6/licenses.html
* Qt Multimedia uses the FFmpeg 7.1.1 shared libraries under GNU LGPL v2.1 or
  later. Copyright the FFmpeg developers. See licenses/ffmpeg/ for attribution
  and license texts. Source at https://github.com/FFmpeg/FFmpeg/tree/n7.1.1
  and build scripts at https://code.qt.io/cgit/qt/qt5.git/tree/coin/provisioning?h=v6.9.3
* The optional standalone FFmpeg command-line tools are separately downloaded
  from https://github.com/GyanD/codexffmpeg/releases/tag/9.1 by the installer.
  Their original license and documentation are in tools/ffmpeg-9.1-essentials_build.
  The portable archive uses the tools supplied by the user.
* OpenSSL 3 is distributed under Apache 2.0. See licenses/Apache-2.0.txt
  and https://github.com/openssl/openssl
* The lzfse extension and library licenses are under
  _internal/lzfse-0.4.2.post1.dist-info/licenses. Source at
  https://pypi.org/project/lzfse/0.4.2.post1/
* The installer uses Inno Setup and its Simplified Chinese translation
  maintained by Zhenghan Yang. See https://jrsoftware.org/inno-setup and
  https://github.com/jrsoftware/issrc/tree/is-6_7_1/Files/Languages/Unofficial
