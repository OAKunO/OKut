import base64
import subprocess
import struct
import tempfile
import unittest
from pathlib import Path

from PySide6.QtGui import QImage
from PySide6.QtWidgets import QApplication

from okut.draft import add_media, append_clip, new_draft
from okut.effects import channel, picture_defaults
from okut.lut import _unpack, read_cube, validate_lut, write_cube
from okut.render import probe, render_command


class LUTTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.path = self.root / "反色.cube"

    def cube(self, n):
        with self.path.open("w") as out:
            out.write(f"LUT_3D_SIZE {n}\n")
            for b in range(n):
                for g in range(n):
                    for r in range(n):
                        out.write(f"{1-r/(n-1):.7f} {1-g/(n-1):.7f} {1-b/(n-1):.7f}\n")
        return read_cube(self.path)

    def test_swift_packed_table(self):
        # Encoded by Sources/OKutCore/ColorLUT.swift for the same inverse cube.
        native = "YnZ4boAAAAAuAAAA5AAAgD84BPQIATgU8AIoASgQOBjyOAj6KAwIATgM8uYAAAAAgD8GAAAAAAAAAGJ2eCQ="
        self.assertEqual(_unpack(2, native), _unpack(2, self.cube(2)["packed"]))

    def test_multiblock_and_size_check(self):
        lut = self.cube(33)
        write_cube(self.path, lut)
        restored = read_cube(self.path)
        self.assertEqual(_unpack(33, lut["packed"]), _unpack(33, restored["packed"]))
        for raw in (b"bad", b"bvxn" + struct.pack("<II", 2**32-1, 0) + b"bvx$", b"bvx2" + bytes(40)):
            with self.assertRaises(ValueError):
                validate_lut({**lut, "packed": base64.b64encode(raw).decode()})

    def test_intensity(self):
        image = QImage(32, 32, QImage.Format.Format_RGB32)
        image.fill(0xffff0000)
        path = self.root / "red.png"
        self.assertTrue(image.save(str(path)))
        draft = new_draft()
        append_clip(draft, add_media(draft, path, probe(path))["id"])
        clip = draft["tracks"][0]["placements"][0]["clip"]
        settings = clip["videoAdjustments"] = picture_defaults()
        grade = settings["color"] = {"enabled": True, "lut": self.cube(2), "parameters": {}}
        for strength in (0, 50, 100):
            grade["parameters"]["lutIntensity"] = channel(strength)
            output = self.root / f"{strength}.png"
            command = render_command(draft, self.root, output, self.root, still=0)
            subprocess.check_output(command, cwd=self.root, timeout=30)
            rgb = QImage(str(output)).pixelColor(10,10)
            self.assertAlmostEqual(rgb.red(), 255*(1-strength/100), delta=6)
            self.assertAlmostEqual(rgb.green(), 255*strength/100, delta=6)
