#pragma once
#include <stdint.h>
#include <stddef.h>

// ---------------------------------------------------------------------------
// 栅格转码核心：Apple URF (image/urf) / PWG Raster (image/pwg-raster) → PCL5
//
// 分层：
//   输入解码（URF / PWG，逐行 modified-PackBits 流式读）
//     → 灰度/1bpp 有序抖动（8x8 Bayer）
//     → PCL5 光栅编码（*r#S / *r#T / *b#W）
// 全程只持有 1 行缓冲（不缓存整页），适合 256KB 环形缓冲的 ESP32-S3。
//
// 纯 C/C++ 标准库实现，不依赖 Arduino，可在 PC 上用 g++ 做逐字节回归。
// ---------------------------------------------------------------------------

// 同步读输入：>0 = 字节数，0 = EOF，<0 = 错误
typedef int (*RasterSrcReadFn)(void *ctx, uint8_t *buf, size_t max);

class RasterXcode {
 public:
  RasterXcode();
  ~RasterXcode();

  // 复位并绑定输入源。数据格式由流头魔数自动判定（RaS2 / UNIRAST）。
  void begin(RasterSrcReadFn readFn, void *ctx);

  // 拉取已转换的 PCL5 字节：>0 = 字节数，0 = 全部结束，<0 = 转码失败
  int read(uint8_t *out, size_t max);

  const char *errorText() const { return errText_; }
  uint32_t pagesDone() const { return pagesDone_; }
  uint32_t rowsDone() const { return rowsTotal_; }

 private:
  enum { OUT_CAP = 2048, IN_CAP = 512, HDR_CAP = 1800, ROW_CAP = 1536 };
  enum PixFmt : uint8_t { PIX_NONE = 0, PIX_K1, PIX_GRAY8, PIX_RGB8 };
  enum State : uint8_t {
    ST_MAGIC = 0,
    ST_URF_HDR,
    ST_PWG_HDR,
    ST_PAGE_INIT,
    ST_ROW_DECODE,
    ST_ROW_EMIT,
    ST_PAGE_END,
    ST_DONE,
  };

  // --- 输入 ---
  RasterSrcReadFn src_ = nullptr;
  void *srcCtx_ = nullptr;
  uint8_t inBuf_[IN_CAP];
  size_t inPos_ = 0, inLen_ = 0;
  bool eof_ = false;
  const char *errText_ = nullptr;

  // --- 输出 / 状态 ---
  uint8_t outBuf_[OUT_CAP];
  size_t outPos_ = 0, outLen_ = 0;
  uint8_t state_ = ST_MAGIC;

  // --- 页头 / 当前页 ---
  uint8_t hdr_[HDR_CAP];
  uint8_t row_[ROW_CAP];
  uint8_t pixFmt_ = PIX_NONE;
  uint32_t width_ = 0, height_ = 0, dpi_ = 0;
  uint32_t rowBytes_ = 0;        // PCL 每行字节数 = ceil(width/8)
  uint32_t y_ = 0;
  uint16_t rowCopiesRemain_ = 0;
  uint32_t urfPagesRemain_ = 0;
  bool urf_ = false;
  uint32_t pagesDone_ = 0, rowsTotal_ = 0;

  // --- 内部方法 ---
  bool fail(const char *why);
  bool srcByte(uint8_t &b);
  size_t readBytesUpTo(uint8_t *dst, size_t n);
  bool requireBytes(uint8_t *dst, size_t n);
  void putPixel(uint32_t x, const uint8_t *px);
  bool decodeRow();
  bool setupPageUrf();
  bool setupPagePwg();
  void step();
};
