#include "raster_conv.h"

#include <stdio.h>
#include <string.h>

namespace {

const uint32_t kMaxWidth  = 12288;   // 1200dpi A4 宽约 9920；600dpi 常用 4960
const uint32_t kMaxHeight = 30000;

// 8x8 有序抖动矩阵（与 scripts/pcl_selftest.py 相同）
const uint8_t kBayer8[64] = {
    0,  32,  8, 40,  2, 34, 10, 42,
   48,  16, 56, 24, 50, 18, 58, 26,
   12,  44,  4, 36, 14, 46,  6, 38,
   60,  28, 52, 20, 62, 30, 54, 22,
    3,  35, 11, 43,  1, 33,  9, 41,
   51,  19, 59, 27, 49, 17, 57, 25,
   15,  47,  7, 39, 13, 45,  5, 37,
   63,  31, 55, 23, 61, 29, 53, 21,
};

inline uint32_t be32(const uint8_t *p) {
  return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
         ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

}  // namespace

RasterXcode::RasterXcode() { begin(nullptr, nullptr); }
RasterXcode::~RasterXcode() {}

void RasterXcode::begin(RasterSrcReadFn readFn, void *ctx) {
  src_ = readFn;
  srcCtx_ = ctx;
  inPos_ = inLen_ = 0;
  eof_ = false;
  errText_ = nullptr;
  outPos_ = outLen_ = 0;
  state_ = ST_MAGIC;
  pixFmt_ = PIX_NONE;
  width_ = height_ = dpi_ = 0;
  rowBytes_ = 0;
  y_ = 0;
  rowCopiesRemain_ = 0;
  urfPagesRemain_ = 0;
  urf_ = false;
  pagesDone_ = rowsTotal_ = 0;
}

bool RasterXcode::fail(const char *why) {
  if (!errText_) errText_ = why;
  return false;
}

// 单字节读取：带 512B 输入缓冲，缓冲空时才回调底层源（底层阻塞）。
bool RasterXcode::srcByte(uint8_t &b) {
  if (inPos_ >= inLen_) {
    if (!src_) { fail("未绑定输入源"); return false; }
    const int n = src_(srcCtx_, inBuf_, sizeof(inBuf_));
    if (n < 0) { fail("读取输入失败"); return false; }
    if (n == 0) { eof_ = true; return false; }
    inPos_ = 0;
    inLen_ = (size_t)n;
  }
  b = inBuf_[inPos_++];
  return true;
}

// 最多读 n 字节；返回实际读到的字节数。中途 EOF 不算错误（调用方判断）。
size_t RasterXcode::readBytesUpTo(uint8_t *dst, size_t n) {
  size_t got = 0;
  while (got < n) {
    uint8_t b;
    if (!srcByte(b)) break;
    dst[got++] = b;
  }
  return got;
}

bool RasterXcode::requireBytes(uint8_t *dst, size_t n) {
  const size_t got = readBytesUpTo(dst, n);
  if (got == n) return true;
  if (errText_) return false;
  return fail(eof_ ? "输入数据在页中途截断" : "读取输入失败");
}

// 单个像素按 8x8 Bayer 抖动成 1bpp（1 = 上墨）。gray: 0 黑 / 255 白。
void RasterXcode::putPixel(uint32_t x, const uint8_t *px) {
  uint32_t gray;
  if (pixFmt_ == PIX_GRAY8) {
    gray = px[0];
  } else {
    gray = (299u * px[0] + 587u * px[1] + 114u * px[2]) / 1000u;
  }
  const uint32_t m = kBayer8[(y_ & 7u) * 8u + (x & 7u)];
  const uint32_t dark = 255u - gray;                 // 上墨量
  if (dark * 128u > (2u * m + 1u) * 255u) {
    row_[x >> 3] |= (uint8_t)(0x80u >> (x & 7u));
  }
}

// 解码一行（lineRepeat 之外的实际像素行），结果放进 row_。
// 行编码（PWG 5102.4 / Apple URF 相同）：
//   行首 1 字节 repeat：该行额外重复 repeat 次（共 repeat+1 行）
//   行内 c < 128  ：下一个像素（bpp/8 字节）重复 c+1 次
//   c == 0x80     ：本行剩余像素全白
//   c > 128       ：后面跟 257-c 个字面像素
bool RasterXcode::decodeRow() {
  memset(row_, 0, rowBytes_);

  if (pixFmt_ == PIX_K1) {
    // PWG black_1：位图 1=黑，行内编码的单位是字节
    uint32_t done = 0;
    while (done < rowBytes_) {
      uint8_t c;
      if (!srcByte(c)) return fail("行数据提前结束");
      if (c == 0x80) break;
      if (c < 128) {
        uint8_t v;
        if (!srcByte(v)) return fail("行数据提前结束");
        const uint32_t n = (uint32_t)c + 1u;
        if (n > rowBytes_ - done) return fail("行重复长度越界");
        memset(row_ + done, v, n);
        done += n;
      } else {
        const uint32_t n = 257u - c;
        if (n > rowBytes_ - done) return fail("行字面量长度越界");
        for (uint32_t i = 0; i < n; ++i) {
          uint8_t v;
          if (!srcByte(v)) return fail("行数据提前结束");
          row_[done++] = v;
        }
      }
    }
  } else {
    const size_t pix = (pixFmt_ == PIX_GRAY8) ? 1 : 3;
    uint32_t x = 0;
    while (x < width_) {
      uint8_t c;
      if (!srcByte(c)) return fail("行数据提前结束");
      if (c == 0x80) break;
      if (c < 128) {
        const uint32_t n = (uint32_t)c + 1u;
        if (n > width_ - x) return fail("行重复长度越界");
        uint8_t px[3] = {0, 0, 0};
        for (size_t k = 0; k < pix; ++k)
          if (!srcByte(px[k])) return fail("行数据提前结束");
        for (uint32_t i = 0; i < n; ++i) putPixel(x++, px);
      } else {
        const uint32_t n = 257u - c;
        if (n > width_ - x) return fail("行字面量长度越界");
        for (uint32_t i = 0; i < n; ++i) {
          uint8_t px[3] = {0, 0, 0};
          for (size_t k = 0; k < pix; ++k)
            if (!srcByte(px[k])) return fail("行数据提前结束");
          putPixel(x++, px);
        }
      }
    }
  }

  // 宽不是 8 的倍数时，把末字节超出宽度的位清掉（避免多出竖线污点）
  if ((width_ & 7u) != 0) {
    row_[rowBytes_ - 1] &= (uint8_t)(0xFFu << (8u - (width_ & 7u)));
  }
  return true;
}

// URF 页头已读入 hdr_（32 字节）
bool RasterXcode::setupPageUrf() {
  const uint32_t bpp = hdr_[0];
  width_  = be32(hdr_ + 12);
  height_ = be32(hdr_ + 16);
  dpi_    = be32(hdr_ + 20);
  if (width_ == 0 || width_ > kMaxWidth || height_ == 0 || height_ > kMaxHeight)
    return fail("URF 页尺寸非法");
  if (dpi_ != 300 && dpi_ != 600) return fail("URF 分辨率不是 300/600 dpi");
  if (bpp == 8)       pixFmt_ = PIX_GRAY8;   // W8：sGray 8bit
  else if (bpp == 24) pixFmt_ = PIX_RGB8;    // SRGB24
  else return fail("URF 位深不支持（只支持 W8 / SRGB24）");
  rowBytes_ = (width_ + 7u) / 8u;
  if (rowBytes_ > sizeof(row_)) return fail("URF 行宽超出缓冲");
  return true;
}

// PWG Raster 页头已读入 hdr_（1796 字节，紧跟在 "RaS2" 之后）
bool RasterXcode::setupPagePwg() {
  const uint32_t resx = be32(hdr_ + 276);
  const uint32_t resy = be32(hdr_ + 280);
  width_  = be32(hdr_ + 372);
  height_ = be32(hdr_ + 376);
  const uint32_t bps    = be32(hdr_ + 384);   // bits per color
  const uint32_t bpp    = be32(hdr_ + 388);   // bits per pixel
  const uint32_t bpl    = be32(hdr_ + 392);   // bytes per line
  const uint32_t order  = be32(hdr_ + 396);
  const uint32_t cs     = be32(hdr_ + 400);   // 3=K, 18=sGray, 19=sRGB

  if (width_ == 0 || width_ > kMaxWidth || height_ == 0 || height_ > kMaxHeight)
    return fail("PWG 页尺寸非法");
  if (resx != resy || (resx != 300 && resx != 600))
    return fail("PWG 分辨率不是 300/600 dpi");
  if (order != 0) return fail("PWG 像素不是 chunky 排列");
  dpi_ = resx;
  (void)bps;

  if (bpp == 1 && cs == 3) {
    pixFmt_ = PIX_K1;
    rowBytes_ = (width_ + 7u) / 8u;
    if (rowBytes_ > sizeof(row_)) return fail("PWG 行宽超出缓冲");
    if (bpl != rowBytes_) return fail("PWG black_1 的 bytesPerLine 不符");
  } else if (bpp == 8 && cs == 18) {
    pixFmt_ = PIX_GRAY8;
    rowBytes_ = (width_ + 7u) / 8u;
    if (rowBytes_ > sizeof(row_)) return fail("PWG 行宽超出缓冲");
  } else if (bpp == 24 && cs == 19) {
    pixFmt_ = PIX_RGB8;
    rowBytes_ = (width_ + 7u) / 8u;
    if (rowBytes_ > sizeof(row_)) return fail("PWG 行宽超出缓冲");
  } else {
    return fail("PWG 像素格式不支持（只支持 black_1 / sgray_8 / srgb_8）");
  }
  return true;
}

// 状态机推进一步。输出缓冲为空时调用；每一步尽量产出字节或结束。
void RasterXcode::step() {
  switch (state_) {
    case ST_MAGIC: {
      uint8_t m[4];
      if (!requireBytes(m, 4)) return;
      if (!memcmp(m, "RaS2", 4)) {
        urf_ = false;
        state_ = ST_PWG_HDR;
        return;
      }
      if (!memcmp(m, "UNIR", 4)) {
        uint8_t rest[4];
        if (!requireBytes(rest, 4)) return;
        if (memcmp(rest, "AST\0", 4)) { fail("URF 魔数不完整"); return; }
        uint8_t pc[4];
        if (!requireBytes(pc, 4)) return;
        urfPagesRemain_ = be32(pc);
        if (urfPagesRemain_ == 0) { fail("URF 页数为 0"); return; }
        urf_ = true;
        state_ = ST_URF_HDR;
        return;
      }
      fail("不是 URF / PWG Raster 数据（魔数不符）");
      return;
    }

    case ST_URF_HDR: {
      if (urfPagesRemain_ == 0) { state_ = ST_DONE; return; }
      if (!requireBytes(hdr_, 32)) return;
      if (!setupPageUrf()) return;
      --urfPagesRemain_;
      y_ = 0;
      state_ = ST_PAGE_INIT;
      return;
    }

    case ST_PWG_HDR: {
      const size_t got = readBytesUpTo(hdr_, 1796);
      if (errText_) return;
      if (got != 1796) {
        if (got == 0 && eof_ && pagesDone_ > 0) { state_ = ST_DONE; return; }
        fail("PWG 页头不完整");
        return;
      }
      if (!setupPagePwg()) return;
      y_ = 0;
      state_ = ST_PAGE_INIT;
      return;
    }

    case ST_PAGE_INIT: {
      if (outLen_ != 0) return;   // 等输出排空
      char cmd[192];
      const int n = snprintf(cmd, sizeof(cmd),
          "\x1b" "E"
          "\x1b" "&l0O"
          "\x1b" "&l0E"
          "\x1b" "*t%luR"
          "\x1b" "*r%luS"
          "\x1b" "*r%luT"
          "\x1b" "*b0M"
          "\x1b" "*p0X"
          "\x1b" "*p0Y"
          "\x1b" "*r1A",
          (unsigned long)dpi_, (unsigned long)width_, (unsigned long)height_);
      if (n <= 0 || (size_t)n >= sizeof(outBuf_)) { fail("PCL 页头过长"); return; }
      memcpy(outBuf_, cmd, (size_t)n);
      outPos_ = 0;
      outLen_ = (size_t)n;
      state_ = ST_ROW_DECODE;
      return;
    }

    case ST_ROW_DECODE: {
      if (y_ >= height_) { state_ = ST_PAGE_END; return; }
      uint8_t rep;
      if (!srcByte(rep)) { fail("行重复字节缺失"); return; }
      if (!decodeRow()) return;
      uint32_t copies = (uint32_t)rep + 1u;
      if (copies > height_ - y_) copies = height_ - y_;
      rowCopiesRemain_ = (uint16_t)(copies - 1u);
      state_ = ST_ROW_EMIT;
      return;
    }

    case ST_ROW_EMIT: {
      if (outLen_ != 0) return;
      char cmd[24];
      const int n = snprintf(cmd, sizeof(cmd), "\x1b*b%luW", (unsigned long)rowBytes_);
      if (n <= 0 || (size_t)n + rowBytes_ > sizeof(outBuf_)) {
        fail("PCL 行数据超出输出缓冲");
        return;
      }
      memcpy(outBuf_, cmd, (size_t)n);
      memcpy(outBuf_ + n, row_, rowBytes_);
      outPos_ = 0;
      outLen_ = (size_t)n + rowBytes_;
      ++y_;
      ++rowsTotal_;
      if (rowCopiesRemain_ > 0) {
        --rowCopiesRemain_;
      } else {
        state_ = ST_ROW_DECODE;
      }
      return;
    }

    case ST_PAGE_END: {
      if (outLen_ != 0) return;
      // 结束光栅（*rB，和 pcl_selftest.py 实测过的序列一致）+ 换页
      static const uint8_t tail[] = {0x1B, '*', 'r', 'B', 0x0C};
      memcpy(outBuf_, tail, sizeof(tail));
      outPos_ = 0;
      outLen_ = sizeof(tail);
      ++pagesDone_;
      if (urf_) {
        state_ = (urfPagesRemain_ > 0) ? ST_URF_HDR : ST_DONE;
      } else {
        state_ = ST_PWG_HDR;
      }
      return;
    }

    case ST_DONE:
    default:
      return;
  }
}

int RasterXcode::read(uint8_t *out, size_t max) {
  if (!out || max == 0) return -1;
  size_t written = 0;
  while (written < max) {
    if (outPos_ < outLen_) {
      size_t n = outLen_ - outPos_;
      if (n > max - written) n = max - written;
      memcpy(out + written, outBuf_ + outPos_, n);
      outPos_ += n;
      written += n;
      if (outPos_ == outLen_) outPos_ = outLen_ = 0;
      continue;
    }
    if (errText_) return written ? (int)written : -1;
    if (state_ == ST_DONE) return written ? (int)written : 0;
    const uint8_t before = state_;
    step();
    if (outPos_ >= outLen_ && !errText_ && state_ != ST_DONE && state_ == before) {
      // 同一状态下 step 既没产出字节也没改状态，才是真的卡住；
      // 从 DECODE 刚切到 EMIT 时状态已变、只是下一步才开始产字节，不算。
      if (state_ == ST_PAGE_INIT || state_ == ST_ROW_EMIT || state_ == ST_PAGE_END) {
        fail("转码状态机无进展");
      }
    }
    if (written > 0 && outPos_ >= outLen_ && (errText_ || state_ == ST_DONE)) {
      return (int)written;
    }
  }
  return (int)written;
}
