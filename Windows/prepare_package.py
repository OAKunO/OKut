"""Prepare the icon, Windows version data and third-party notices for a release."""

import hashlib
import shutil
import sys
import sysconfig
from importlib.metadata import distribution
from pathlib import Path
from urllib.request import urlopen

from PIL import Image

from okut import __version__

META = Path(".build/windows-meta")
LICENSES = META / "licenses"
# Only download pinned, non-executable resources. Check before adding to the build.
RESOURCES = {
    "jrsoftware/issrc/is-6_7_1/Files/Languages/Unofficial": {
        "ChineseSimplified.isl": "7d544b9bb1d142cfa11f2e5d3cc8abe2e55f8e066c5124e3772675aa236e1278",
    },
    "qt/qtbase/v6.9.3/LICENSES": {
        "LGPL-3.0-only.txt": "da7eabb7bafdf7d3ae5e9f223aa5bdc1eece45ac569dc21b3b037520b4464768",
        "GPL-3.0-only.txt": "8ceb4b9ee5adedde47b31e975c1d90c73ad27b6b165a1dcd80c7c545eb65b903",
        "Apache-2.0.txt": "e3ba223bb1423f0aad8c3dfce0fe3148db48926d41e6fbc3afbbf5ff9e1c89cb",
    },
    "qt/qtmultimedia/v6.9.3/src/3rdparty/ffmpeg": {
        "LICENSE.LGPL-2.1-or-later.txt": "1ccf09bf2f598308df4bed9cd8e9657dc5cd0973d2800318f2e241486e2edf3f",
        "LICENSE.BSD-2-Clause.txt": "f32fb3b417a194167cfad068223fc975ba96c5960513a10f66a3c28720aec1df",
        "LICENSE.BSD-Source-Code.txt": "1f1b677d26ab73e159a55c3a914cf12d888e18a9d0d469fedab4aa6e5a48b1c0",
        "LICENSE.BSL-1.0.txt": "84c6ef3ea9e3254a54d0acf5d3e0c61ae011b8fef7dd6940591cf060e6380a8f",
        "LICENSE.IJG.txt": "7658542977bfdced9e1059a6c934ce4281de76d103b831007b825917dc62511a",
        "LICENSE.ISC.txt": "f2ec607f67bb0dd3053b49835b02110d5cd0f8eb6da3aac4dc0b142a6b299be9",
        "LICENSE.MIT.txt": "b85dcd3e453d05982552c52b5fc9e0bdd6d23c6f8e844b984a88af32570b0cc0",
        "LICENSE.Zlib.txt": "bfb1112d49db5b1daecdfef24bd7e2f3ea0bafb33aa67aa0ab51e2bf8407c03d",
        "qt_attribution.json": "a70162c7362a26f32a580c8fa6fc28a344e20a146f9af3f310e405e3b80116d9",
    },
}


def verified_resource(url, digest, dest):
    if dest.exists() and hashlib.sha256(dest.read_bytes()).hexdigest() == digest:
        return
    for attempt in range(3):
        try:
            with urlopen(url, timeout=30) as response:
                data = response.read(1024 * 1024)
            break
        except OSError:
            if attempt == 2:
                raise
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"Unexpected checksum for {url}")
    dest.write_bytes(data)


def prepare():
    (LICENSES / "ffmpeg").mkdir(parents=True, exist_ok=True)
    for location, files in RESOURCES.items():
        folder = LICENSES / "ffmpeg" if location.endswith("/ffmpeg") else LICENSES
        for name, digest in files.items():
            dest = (META if name.endswith(".isl") else folder) / name
            verified_resource(f"https://raw.githubusercontent.com/{location}/{name}", digest, dest)
    python_license = Path(sys.base_prefix) / "LICENSE.txt"
    if not python_license.is_file():
        python_license = Path(sysconfig.get_path("stdlib")) / "LICENSE.txt"
    shutil.copyfile(python_license, LICENSES / "Python.txt")
    package = distribution("pyinstaller")
    license_file = next(f for f in package.files if str(f).endswith(".dist-info/licenses/COPYING.txt"))
    shutil.copyfile(license_file.locate(), LICENSES / "PyInstaller.txt")
    with Image.open("Resources/OKut.png") as icon:
        icon.save(META / "OKut.ico", sizes=[(i, i) for i in (16, 24, 32, 48, 64, 128, 256)])
    version = __version__.replace("-windows.", ".")
    parts = tuple(map(int, version.split(".")))
    (META / "version.iss").write_text(
        f'#define ProductVersion "{__version__}"\n#define FileVersion "{version}"\n', encoding="ascii")
    (META / "version.txt").write_text(f"""VSVersionInfo(
        ffi=FixedFileInfo(filevers={parts}, prodvers={parts}, flags=2, OS=0x40004, fileType=1),
        kids=[StringFileInfo([StringTable('040904B0', [
            StringStruct('FileDescription', 'OKut for Windows (community preview)'),
            StringStruct('OriginalFilename', 'OKut.exe'),
            StringStruct('FileVersion', '{version}'),
            StringStruct('ProductName', 'OKut'),
            StringStruct('ProductVersion', '{__version__}')])]),
            VarFileInfo([VarStruct('Translation', [1033, 1200])])])""", encoding="ascii")


if __name__ == "__main__":
    prepare()
