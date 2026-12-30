## v1.5.7.1

仅包含 **P1（板端 URF/PWG Raster → PCL5 + IPP deflate）** 与两处实机修复；**不含 P2**（HP ZjStream / JBIG1 主机型打印路径）。

### 新增：P1 板端栅格转码

- 打印机原生支持客户端格式时保持**零转换直通**，行为不变。
- 打印机不原生支持、但自报支持 PCL5/PCL6 时，固件把 IPP 收到的 **URF（`UNIRAST`：W8 / SRGB24）** 或 **PWG Raster（`RaS2`：`black_1` / `sgray_8` / `srgb_8`）** 逐行解码，经 8×8 Bayer 有序抖动转 1bpp，再输出 PCL5 光栅（`*t#R` / `*r#S/#T` / `*b#W`）。
  - 只占一行缓冲，不缓存整页；
  - 可转码的 PCL5 机器对外补报 `image/pwg-raster` + `image/urf`，并可通过 AirPrint / Mopria 发现；
  - 既非原生支持也不能转码时明确返回 `0x040A`，不把原始栅格灌给打印机。
- 新增 `POST /api/xcode`（`on=1/0`，NVS 保存）与 `/api/status` 的 `cfg.xcode`，用于在原生支持 URF 的机器（如 M203d）上强制走转码做对比测试。

### 新增：IPP 文档压缩 deflate

- `compression-supported` 通告 `deflate` / `none`；
- 用 ESP-ROM 的 `tinfl_decompress` 做 zlib 流式解压（32KB 字典环放 PSRAM），解压后既可直通也可继续进入栅格转码；
- 损坏、截断或不支持的压缩方式会明确报错，不会把压缩字节当文档送出。

### 实机修复（相对 v1.5.7）

1. **转码状态机误判**：从 `ST_ROW_DECODE` 刚切到 `ST_ROW_EMIT`、尚未产出字节的那一步曾被判为“状态机无进展”，导致 71 字节即中止。改为只有同一状态内既无输出又无状态变化才报错。
2. **tinfl 字典掩码错误**：`tinfl_decompress` 环形模式要求 `pOut_buf_size` 传“到环尾的完整空间”`32768 - ringPos`；原实现传的是调用者本次小缓冲（如 512），tinfl 据此把字典当成 512 字节，首次 LZ 回溯即 `FAILED`。已修正，并增加 `pendPos/pendLen` 暂存单次解压超出调用者缓冲的剩余字节。

### 实机验证（HP LaserJet M203d，`force_xcode=1`）

| 测试 | 压缩 | 结果 | 输出字节 | CRC |
|---|---|---|---|---|
| PWG sgray_8 | 无 | ✅ | 72,129 | MATCH |
| PWG black_1 | 无 | ✅ | 72,129 | MATCH |
| URF W8 | deflate | ✅ | 72,129 | MATCH |
| PWG sRGB_8 | deflate | ✅ | 72,129 | MATCH |
| URF W8 | 无 | ✅ | 72,129 | MATCH |
| PWG black_1 | deflate | ✅ | 72,129 | MATCH |
| PWG sgray_8（关闭强制转码，原生直通） | 无 | ✅ | 21,255 | MATCH |

全部 `ok=True`、无 USB 错误、`buf_corrupt=0`。

### 固件下载

| 文件 | 说明 |
|---|---|
| `esp32s3-usb-print-server-v1.5.7.1-release.bin` | 正式版整片镜像（含 bootloader / 分区表），烧到 `0x0`，**推荐** |
| `esp32s3-usb-print-server-v1.5.7.1-debug.bin` | 调试版整片镜像（全量日志），烧到 `0x0` |
| `SHA256SUMS.txt` | 校验值 |

只升级 app（保留 Wi-Fi / 双面配置）：把仓库里 `firmware/release/firmware.bin` 烧到 `0x10000`。

```bash
esptool.py --chip esp32s3 --port COM11 --baud 460800 write-flash 0x0 esp32s3-usb-print-server-v1.5.7.1-release.bin
```
