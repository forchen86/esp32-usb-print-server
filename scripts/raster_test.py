#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""栅格测试页生成/发送器：验证板端 URF/PWG → PCL5 转码与 IPP deflate 解压。

生成一张小尺寸测试页（5 条灰阶带 + 黑边框），按指定栅格格式（PWG RaS2 或
Apple URF）编码，可选 zlib 压缩，再通过 IPP Print-Job 发给打印服务器。

用法：
    python scripts/raster_test.py 192.168.10.43 --fmt pwg-gray
    python scripts/raster_test.py 192.168.10.43 --fmt pwg-gray --zlib
    python scripts/raster_test.py 192.168.10.43 --fmt urf-gray
    python scripts/raster_test.py 192.168.10.43 --fmt pwg-k
    python scripts/raster_test.py --fmt pwg-gray --save test.pwg     # 只生成不发送
"""
import http.client
import socket
import struct
import sys
import time
import zlib

WIDTH = 900
HEIGHT = 600
DPI = 300


def be32(v):
    return struct.pack(">I", v & 0xFFFFFFFF)


def build_pixels():
    """返回灰度行列表：白 / 75% / 50% / 25% / 黑 五条带 + 四周 8px 黑边框（0=黑 255=白）。"""
    bands = [255, 191, 128, 64, 0]
    rows = []
    for y in range(HEIGHT):
        row = bytearray(WIDTH)
        if y < 8 or y >= HEIGHT - 8:
            for x in range(WIDTH):
                row[x] = 0
        else:
            if y >= HEIGHT - 48:
                # 底部 48 行画 1px 宽黑白竖条（检验抖动/边缘）
                for x in range(8, WIDTH - 8):
                    row[x] = 0 if (x // 8) % 2 == 0 else 255
            else:
                base = bands[(y // 100) % len(bands)]
                for x in range(WIDTH):
                    row[x] = base
        for x in range(8):
            row[x] = 0
            row[WIDTH - 1 - x] = 0
        rows.append(bytes(row))
    return rows


def pack_1bit(gray_rows):
    out = []
    for row in gray_rows:
        b = bytearray((WIDTH + 7) // 8)
        for x, v in enumerate(row):
            if v < 128:
                b[x >> 3] |= 0x80 >> (x & 7)
        out.append(bytes(b))
    return out


def encode_line_runs(units):
    """PWG/URF 行内编码：units 为字节块（1bpp 时 1 块=1 字节；像素时 1 块=像素）。"""
    out = bytearray()
    pos = 0
    while pos < len(units):
        if len(units) - pos == 1:
            out.append(0)            # repeat 1 次
            out += units[pos]
            pos += 1
            continue
        n = min(128, len(units) - pos)
        if n == 1:
            out.append(0)
            out += units[pos]
            pos += 1
        else:
            out.append(257 - n)      # literal n 个
            for i in range(n):
                out += units[pos + i]
            pos += n
    return bytes(out)


def make_pwg(fmt):
    """fmt: gray(sgray_8) / rgb(srgb_8) / k(black_1)"""
    gray_rows = build_pixels()
    if fmt == "k":
        bpl = (WIDTH + 7) // 8
        cs, bpc, bpp, ncol = 3, 1, 1, 1
        rows = pack_1bit(gray_rows)
        unit_rows = [[bytes([v]) for v in r] for r in rows]
    elif fmt == "gray":
        bpl = WIDTH
        cs, bpc, bpp, ncol = 18, 8, 8, 1
        unit_rows = [[bytes([v]) for v in r] for r in gray_rows]
    elif fmt == "rgb":
        bpl = WIDTH * 3
        cs, bpc, bpp, ncol = 19, 8, 24, 3
        unit_rows = [[bytes([v, v, v]) for v in r] for r in gray_rows]
    else:
        raise SystemExit("不支持的 fmt: " + fmt)

    hdr = bytearray(1796)
    hdr[0:12] = b"PwgRaster\x00\x00\x00"
    # CUPS 头字段（大端）
    for off, val in (
        (272, 0),                 # Duplex: 0 simplex
        (276, DPI), (280, DPI),   # HWResolution
        (368, 0),                 # Tumble
        (372, WIDTH), (376, HEIGHT),
        (384, bpc), (388, bpp), (392, bpl),
        (396, 0),                 # ColorOrder: chunky
        (400, cs), (420, ncol),
        (452, 1),                 # TotalPageCount
        (456, 1), (460, 1),       # CrossFeed/FeedTransform
    ):
        hdr[off:off + 4] = be32(val)

    out = bytearray(b"RaS2")
    out += hdr
    for units in unit_rows:
        out.append(0)                 # line repeat: 不重复
        body = encode_line_runs(units)
        out += body
    return bytes(out)


def make_urf(fmt):
    """fmt: gray(W8) / rgb(SRGB24)"""
    gray_rows = build_pixels()
    if fmt == "gray":
        bpp, cs = 8, 0            # sGray
        unit_rows = [[bytes([v]) for v in r] for r in gray_rows]
    elif fmt == "rgb":
        bpp, cs = 24, 1           # sRGB
        unit_rows = [[bytes([v, v, v]) for v in r] for r in gray_rows]
    else:
        raise SystemExit("不支持的 urf fmt: " + fmt)

    page_hdr = bytearray(32)
    page_hdr[0] = bpp
    page_hdr[1] = cs
    page_hdr[2] = 1               # simplex
    page_hdr[3] = 4               # normal quality
    page_hdr[12:16] = be32(WIDTH)
    page_hdr[16:20] = be32(HEIGHT)
    page_hdr[20:24] = be32(DPI)

    out = bytearray(b"UNIRAST\x00")
    out += be32(1)                # 1 页
    out += page_hdr
    for units in unit_rows:
        out.append(0)
        out += encode_line_runs(units)
    return bytes(out)


def ipp_request(doc, fmt, use_zlib, host):
    def attr(tag, name, value):
        nb = name.encode()
        vb = value.encode()
        return bytes([tag]) + struct.pack(">H", len(nb)) + nb + struct.pack(">H", len(vb)) + vb

    b = bytearray()
    b += bytes([0x01, 0x01])          # IPP 1.1
    b += struct.pack(">H", 0x0002)    # Print-Job
    b += be32(1)                      # request-id
    b += bytes([0x01])                # operation-attributes group
    b += attr(0x47, "attributes-charset", "utf-8")
    b += attr(0x48, "attributes-natural-language", "en")
    b += attr(0x45, "printer-uri", "ipp://%s:631/ipp/print" % host)
    b += attr(0x42, "requesting-user-name", "raster-test")
    b += attr(0x42, "job-name", "raster-test-" + fmt)
    b += attr(0x49, "document-format",
              "image/pwg-raster" if fmt.startswith("pwg") else "image/urf")
    if use_zlib:
        b += attr(0x44, "compression", "deflate")
    b += bytes([0x03])                # end-of-attributes
    b += doc
    return bytes(b)


def send_ipp(host, body):
    conn = http.client.HTTPConnection(host, 631, timeout=30)
    conn.request("POST", "/ipp/print", body, {"Content-Type": "application/ipp"})
    resp = conn.getresponse()
    data = resp.read()
    conn.close()
    status = struct.unpack(">H", data[2:4])[0] if len(data) >= 4 else -1
    return resp.status, status, data


def main():
    args = sys.argv[1:]
    host = None
    fmt = None
    use_zlib = False
    save = None
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--fmt" and i + 1 < len(args):
            fmt = args[i + 1]; i += 2
        elif a == "--zlib":
            use_zlib = True; i += 1
        elif a == "--save" and i + 1 < len(args):
            save = args[i + 1]; i += 2
        elif not a.startswith("-") and host is None:
            host = a; i += 1
        else:
            print(__doc__); return 1
    if not fmt:
        fmt = "pwg-gray"
    if fmt.startswith("pwg"):
        doc = make_pwg(fmt.split("-", 1)[1])
    elif fmt.startswith("urf"):
        doc = make_urf(fmt.split("-", 1)[1])
    else:
        print("未知 --fmt，可用：pwg-gray / pwg-rgb / pwg-k / urf-gray / urf-rgb"); return 1
    payload = zlib.compress(doc) if use_zlib else doc
    print("生成 %s：%d 字节（zlib 后 %d 字节），%dx%d @%ddpi" %
          (fmt, len(doc), len(zlib.compress(doc)), WIDTH, HEIGHT, DPI))
    if save:
        open(save, "wb").write(payload)
        print("已保存:", save)
    if host:
        http_status, ipp_status, raw = send_ipp(host, ipp_request(payload, fmt, use_zlib, host))
        print("IPP 响应: HTTP %d, ipp-status=0x%04X, %d 字节" % (http_status, ipp_status, len(raw)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
