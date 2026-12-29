import os
import sys
from pathlib import Path

from PySide6.QtGui import QIcon
from PySide6.QtWidgets import QApplication

from okut import __version__
from okut.editor import Editor


STYLE = """
QMainWindow, QDialog, QMenuBar, QMenu { background: #f8f5ee; }
QWidget { color: #28221b; font-size: 13px; }
QWidget#panel { background: #fffefa; border: 1px solid #e7e3da; border-radius: 10px; }
QLabel#heading { font-size: 14px; font-weight: 600; padding: 2px 0 3px; }
QLabel#logo { font-size: 20px; font-weight: 700; padding: 0 14px 0 5px; }
QPushButton, QAbstractSpinBox, QLineEdit, QPlainTextEdit, QComboBox, QListWidget {
  background: #fcfaf5; border: 1px solid #ded8cc; border-radius: 6px; padding: 5px; }
QPushButton { padding: 6px 10px; }
QPushButton#primary { background: #f5e0b0; border-color: #debd7f; font-weight: 600; }
QPushButton:hover, QPushButton#primary:hover { background: #fbeaca; border-color: #cdaa6a; }
QPushButton:disabled, QPushButton#primary:disabled { background: #f7f5ef; color: #ab9e8d; border-color: #eeeae0; }
QListWidget::item { padding: 8px 4px; }
QListWidget::item:selected, QMenu::item:selected, QMenuBar::item:selected { background: #fbf0d5; color: #774715; }
QSplitter::handle { background: #eee9df; width: 6px; height: 6px; }
QToolTip { color: #28221b; background: #fffefa; }
"""


def use_private_ffmpeg(directory):
    # Only the installed application and its children see the optional private tools.
    tools = directory / "tools/ffmpeg-9.1-essentials_build/bin"
    if all((tools / name).is_file() for name in ("ffmpeg.exe", "ffprobe.exe")):
        os.environ["PATH"] = os.pathsep.join((str(tools), os.environ.get("PATH", "")))


def main():
    if getattr(sys, "frozen", False):
        use_private_ffmpeg(Path(sys.executable).parent)
    if sys.argv[1:2] == ["--mcp"]:
        from okut.mcp import run
        if len(sys.argv) != 3 or not sys.stdin or not sys.stdout:
            raise SystemExit("Usage: python Windows/main.py --mcp <path to OKut.json>")
        return run(Path(sys.argv[2]))
    app = QApplication(sys.argv)
    app.setApplicationName("OKut")
    app.setApplicationVersion(__version__)
    app.setStyle("Fusion")
    app.setStyleSheet(STYLE)
    root = Path(getattr(sys, "_MEIPASS", Path(__file__).resolve().parents[1]))
    app.setWindowIcon(QIcon(str(root / "Resources/OKut.png")))
    window = Editor()
    window.show()
    if "--smoke-test" in sys.argv:
        from tempfile import TemporaryDirectory
        from okut.ai import add_sound
        from okut.draft import SCALE, add_text, new_draft, save_draft, load_draft
        from okut.preview import render_movie
        from okut.render import probe
        app.processEvents()
        try:
            with TemporaryDirectory() as directory:
                root = Path(directory)
                project = new_draft()
                project["canvas"] = dict(width=320, height=180, frameTicks=2000)
                add_text(project, "测试 OKut", 0, SCALE)
                add_sound(project, root / "点击.wav", "click", 0)
                save_draft(project, root / "OKut.json")
                project = load_draft(root / "OKut.json")
                movie = root / "preview.mp4"
                if not render_movie(window, project, root, movie):
                    return 1
                info = probe(movie)
                if info["duration"] != SCALE or not info["hasAudio"]:
                    return 1
        finally:
            window.close()
        return 0
    elif len(sys.argv) > 1:
        window.open_path(Path(sys.argv[1]).absolute())
    return app.exec()


if __name__ == "__main__":
    sys.exit(main())
