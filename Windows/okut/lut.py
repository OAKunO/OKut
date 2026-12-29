"""3D .cube interchange with the packed SIMD4<Float> grid in ColorLUT.swift."""

import base64
import math
import struct
from functools import lru_cache

import lzfse


def _check(condition):
    if not condition:
        raise ValueError("LUT 文件格式、尺寸或色表数据无效。")


def _domain(low, high):
    _check(len(low) == len(high) == 3)
    for a,b in zip(low, high):
        _check(-3.4e38 < a < b < 3.4e38 and b-a > 3e-39)


def read_cube(path):
    _check(path.suffix.lower() == ".cube" and path.stat().st_size <= 32*1024**2)
    bounds = {}
    dimension = None
    table = bytearray()
    with path.open(encoding="utf-8-sig") as file:
        for line in file:
            parts = line.partition("#")[0].split()
            if not parts or parts[0] == "TITLE":
                continue
            key = parts[0]
            if key == "LUT_3D_SIZE":
                _check(not dimension and len(parts)==2)
                dimension = int(parts[1])
                _check(2 <= dimension <= 65)
            elif key in ("DOMAIN_MIN", "DOMAIN_MAX"):
                _check(not table and key not in bounds and len(parts)==4)
                bounds[key] = list(map(float, parts[1:]))
            elif key == "LUT_3D_INPUT_RANGE":
                _check(not table and not bounds and len(parts)==3)
                bounds = {"DOMAIN_MIN": [float(parts[1])]*3, "DOMAIN_MAX": [float(parts[2])]*3}
            else:
                _check(dimension and len(parts)==3 and len(table) < dimension**3*16)
                rgb = list(map(float, parts))
                _check(all(abs(v) < 3.4e38 for v in rgb))
                table.extend(struct.pack("<4f", *rgb, 1))
    _check(dimension and len(table) == dimension**3*16)
    low = bounds.get("DOMAIN_MIN", [0]*3)
    high = bounds.get("DOMAIN_MAX", [1]*3)
    _domain(low, high)
    packed = lzfse.compress(bytes(table))
    return {"dimension": dimension, "name": path.name, "minimum": low, "maximum": high,
            "packed": base64.b64encode(packed).decode("ascii")}


@lru_cache(maxsize=2)
def _unpack(dimension, packed):
    # The Python binding auto-grows its output buffer. Never pass it the
    # complete untrusted stream. Decode one bounded block at a time, retaining
    # only the 256 KiB history available to the next block's match distances.
    _check(type(dimension) is int and 2 <= dimension <= 65)
    expected = dimension**3 * 16
    _check(isinstance(packed, str) and len(packed) <= 2*expected+65536)
    data = base64.b64decode(packed, validate=True)
    table = bytearray()
    pos = 0
    try:
        for _ in range(256):
            if data[pos:pos+4] == b"bvx$":
                _check(pos+4 == len(data) and len(table) == expected)
                return bytes(table)
            magic, raw = struct.unpack_from("<4sI", data, pos)
            _check(0 < raw <= expected-len(table))
            if magic == b"bvx-":
                end = pos+8+raw
                table.extend(data[pos+8:end])
            else:
                if magic == b"bvxn":
                    end = pos+12+struct.unpack_from("<I", data, pos+8)[0]
                elif magic == b"bvx2":
                    literals, matches, header = struct.unpack_from("<QQI", data, pos+8)
                    _check(32 <= header <= 752 and (literals >> 40 & 0xfffff) <= 10000)
                    end = pos+header + (literals >> 20 & 0xfffff) + (matches >> 40 & 0xfffff)
                elif magic == b"bvx1":
                    count, literals, matches = struct.unpack_from("<III", data, pos+16)
                    _check(count <= 10000)
                    end = pos+772+literals+matches
                else:
                    raise ValueError("无法识别 LUT 压缩格式。")
                _check(end <= len(data)-4)
                history = table[-262144:]
                prefix = struct.pack("<4sI", b"bvx-", len(history)) + history if history else b""
                result = lzfse.decompress(prefix + data[pos:end] + b"bvx$")
                _check(len(result) == len(history)+raw)
                table.extend(result[len(history):])
            pos = end
    except (lzfse.error, struct.error) as error:
        raise ValueError("草稿中的 LUT 色表损坏。") from error
    raise ValueError("LUT 数据块过多。")


def validate_lut(lut):
    _check(isinstance(lut["name"], str))
    _domain(lut["minimum"], lut["maximum"])
    _unpack(lut["dimension"], lut["packed"])


def write_cube(path, lut):
    validate_lut(lut)
    table = _unpack(lut["dimension"], lut["packed"])
    with path.open("w", encoding="ascii") as file:
        file.write(f"LUT_3D_SIZE {lut['dimension']}\n")
        for key, name in (("minimum", "DOMAIN_MIN"), ("maximum", "DOMAIN_MAX")):
            file.write(name + " " + " ".join(f"{v:.9g}" for v in lut[key]) + "\n")
        for r,g,b,_ in struct.iter_unpack("<4f", table):
            _check(math.isfinite(r) and math.isfinite(g) and math.isfinite(b))
            file.write(f"{r:.9g} {g:.9g} {b:.9g}\n")
