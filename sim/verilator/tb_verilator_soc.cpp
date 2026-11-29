// ============================================================================
// sim/verilator/tb_verilator_soc.cpp — Nexys 4 DDR RV32IMA-Sv32 Linux 高速仿真平台
// ----------------------------------------------------------------------------
// 功能:
//   1. 直接例化纯 Verilog-2001 顶层 rv32_soc (100 MHz 时钟模型)
//   2. 128 MB (可配) 统一 DDR2 主存模型 (0x8000_0000 .. 0x87FF_FFFF)
//   3. 交互式 NS16550A 串口控制台 (支持 Ctrl-C 透传给 Linux, Ctrl-A x 退出)
//   4. 完整 SPI Mode 0 SDHC 存储卡模型，直连主机真实镜像文件 (支持最大 32 GB+):
//        - 支持 CMD0/8/9/10/12/13/16/17/18/24/25/55/58/59 与 ACMD41/ACMD51
//        - 实时计算 CSD v2.0 容量与标准 CRC7 / CRC16-CCITT，兼容主线 Linux mmc_spi
//        - 读写直接同步至主机 sd_linux.img，可在仿真内持久化 ext4 文件与 swap
// ============================================================================

#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fcntl.h>
#include <fstream>
#include <iostream>
#include <string>
#include <termios.h>
#include <unistd.h>
#include <vector>

#include "Vrv32_soc.h"
#include "verilated.h"

static constexpr uint32_t SOC_RAM_BASE = 0x80000000u;
static volatile sig_atomic_t g_stop_requested = 0;

static void handle_signal(int) { g_stop_requested = 1; }

// ---- 终端原始模式管理 (Ctrl-C 透传给客体 Linux, Ctrl-A x 退出仿真) ----
class RawTerminal {
public:
  RawTerminal() = default;
  ~RawTerminal() { restore(); }

  void enable() {
    if (!isatty(STDIN_FILENO)) return;
    if (tcgetattr(STDIN_FILENO, &orig_termios_) != 0) return;
    orig_flags_ = fcntl(STDIN_FILENO, F_GETFL, 0);

    termios raw = orig_termios_;
    raw.c_lflag &= static_cast<tcflag_t>(~(ECHO | ICANON | ISIG | IEXTEN));
    raw.c_iflag &= static_cast<tcflag_t>(~(IXON | ICRNL | BRKINT | INPCK | ISTRIP));
    raw.c_cc[VMIN] = 0;
    raw.c_cc[VTIME] = 0;
    tcsetattr(STDIN_FILENO, TCSANOW, &raw);
    fcntl(STDIN_FILENO, F_SETFL, orig_flags_ | O_NONBLOCK);
    active_ = true;
  }

  void restore() {
    if (!active_) return;
    tcsetattr(STDIN_FILENO, TCSANOW, &orig_termios_);
    fcntl(STDIN_FILENO, F_SETFL, orig_flags_);
    active_ = false;
  }

private:
  bool active_ = false;
  termios orig_termios_{};
  int orig_flags_ = 0;
};

// ---- 标准 SD CRC7 / CRC16-CCITT ----
static uint8_t sd_crc7(const uint8_t *buf, size_t len) {
  uint8_t crc = 0;
  for (size_t i = 0; i < len; ++i) {
    uint8_t d = buf[i];
    for (int b = 0; b < 8; ++b) {
      crc <<= 1;
      if (((d ^ crc) & 0x80u) != 0) crc ^= 0x09u;
      d <<= 1;
    }
  }
  return static_cast<uint8_t>(((crc & 0x7Fu) << 1) | 0x01u);
}

static uint16_t sd_crc16(const uint8_t *buf, size_t len) {
  uint16_t crc = 0;
  for (size_t i = 0; i < len; ++i) {
    crc ^= static_cast<uint16_t>(buf[i]) << 8;
    for (int b = 0; b < 8; ++b) {
      crc = (crc & 0x8000u) ? static_cast<uint16_t>((crc << 1) ^ 0x1021u)
                            : static_cast<uint16_t>(crc << 1);
    }
  }
  return crc;
}

// ---- 主机文件映射的 SPI Mode 0 SDHC 卡模型 (兼容 BootROM 与 Linux mmc_spi) ----
class SpiSdCard {
public:
  bool open_image(const std::string &path, bool read_only) {
    read_only_ = read_only;
    std::ios::openmode mode = std::ios::binary | std::ios::in;
    if (!read_only_) mode |= std::ios::out;
    file_.open(path, mode);
    if (!file_.is_open()) return false;

    file_.seekg(0, std::ios::end);
    std::streamoff sz = file_.tellg();
    if (sz < 0) return false;
    total_sectors_ = static_cast<uint64_t>(sz) / 512ull;
    if (total_sectors_ < 2048ull) total_sectors_ = 2048ull;
    attached_ = true;
    return true;
  }

  bool attached() const { return attached_; }
  uint64_t total_sectors() const { return total_sectors_; }

  uint8_t step(uint8_t cs_n, uint8_t sck, uint8_t mosi) {
    if (!attached_ || cs_n) {
      sck_prev_ = sck;
      bit_cnt_ = 0;
      cmd_idx_ = 0;
      tx_buf_.clear();
      tx_pos_ = 0;
      tx_byte_ = 0xFF;
      multi_read_ = false;
      wr_state_ = WrState::IDLE;
      return 1;
    }

    // Mode 0: 上升沿采样 MOSI
    if (sck && !sck_prev_) {
      rx_byte_ = static_cast<uint8_t>((rx_byte_ << 1) | (mosi & 1u));
      if (++bit_cnt_ == 8) {
        bit_cnt_ = 0;
        on_rx_byte(rx_byte_);
      }
    }

    // Mode 0: 下降沿推出下一位 MISO
    if (!sck && sck_prev_) {
      if (bit_cnt_ == 0) {
        if (tx_pos_ < tx_buf_.size()) {
          tx_byte_ = tx_buf_[tx_pos_++];
        } else if (multi_read_) {
          queue_data_block(multi_lba_++);
          tx_byte_ = tx_buf_[tx_pos_++];
        } else {
          tx_byte_ = 0xFF;
        }
        miso_ = static_cast<uint8_t>((tx_byte_ >> 7) & 1u);
      } else {
        tx_byte_ = static_cast<uint8_t>((tx_byte_ << 1) | 1u);
        miso_ = static_cast<uint8_t>((tx_byte_ >> 7) & 1u);
      }
    }

    sck_prev_ = sck;
    return miso_;
  }

private:
  enum class WrState { IDLE, WAIT_TOKEN, RECV_DATA, RECV_CRC1, RECV_CRC2 };

  void read_sector(uint64_t lba, uint8_t out[512]) {
    std::memset(out, 0, 512);
    if (!file_.is_open() || lba >= total_sectors_) return;
    file_.clear();
    file_.seekg(static_cast<std::streamoff>(lba * 512ull), std::ios::beg);
    file_.read(reinterpret_cast<char *>(out), 512);
  }

  void write_sector(uint64_t lba, const uint8_t in[512]) {
    if (read_only_ || !file_.is_open() || lba >= total_sectors_) return;
    file_.clear();
    file_.seekp(static_cast<std::streamoff>(lba * 512ull), std::ios::beg);
    file_.write(reinterpret_cast<const char *>(in), 512);
    file_.flush();
  }

  void queue_data_block(uint64_t lba) {
    uint8_t sec[512];
    read_sector(lba, sec);
    uint16_t crc = sd_crc16(sec, 512);
    tx_buf_.clear();
    tx_pos_ = 0;
    tx_buf_.push_back(0xFE);
    tx_buf_.insert(tx_buf_.end(), sec, sec + 512);
    tx_buf_.push_back(static_cast<uint8_t>(crc >> 8));
    tx_buf_.push_back(static_cast<uint8_t>(crc & 0xFF));
  }

  void queue_packet(const uint8_t *data, size_t len) {
    uint16_t crc = sd_crc16(data, len);
    tx_buf_.push_back(0xFE);
    tx_buf_.insert(tx_buf_.end(), data, data + len);
    tx_buf_.push_back(static_cast<uint8_t>(crc >> 8));
    tx_buf_.push_back(static_cast<uint8_t>(crc & 0xFF));
  }

  void on_rx_byte(uint8_t b) {
    // 处理 CMD24 / CMD25 写数据状态机
    if (wr_state_ != WrState::IDLE) {
      if (wr_state_ == WrState::WAIT_TOKEN) {
        if (b == 0xFE || (wr_multi_ && b == 0xFC)) {
          wr_state_ = WrState::RECV_DATA;
          wr_cnt_ = 0;
        } else if (wr_multi_ && b == 0xFD) {
          wr_multi_ = false;
          wr_state_ = WrState::IDLE;
          tx_buf_.clear();
          tx_pos_ = 0;
          tx_buf_.push_back(0xFF);
        }
        return;
      }
      if (wr_state_ == WrState::RECV_DATA) {
        wr_buf_[wr_cnt_++] = b;
        if (wr_cnt_ == 512) wr_state_ = WrState::RECV_CRC1;
        return;
      }
      if (wr_state_ == WrState::RECV_CRC1) {
        wr_state_ = WrState::RECV_CRC2;
        return;
      }
      if (wr_state_ == WrState::RECV_CRC2) {
        write_sector(wr_lba_, wr_buf_);
        tx_buf_.clear();
        tx_pos_ = 0;
        tx_buf_.push_back(0x05);  // Data accepted token
        tx_buf_.push_back(0xFF);  // Ready (not busy)
        if (wr_multi_) {
          ++wr_lba_;
          wr_state_ = WrState::WAIT_TOKEN;
        } else {
          wr_state_ = WrState::IDLE;
        }
        return;
      }
    }

    // CMD18 多块读期间允许主机发 CMD12 中断传输
    if (multi_read_ && cmd_idx_ == 0 && b == 0x4C) {
      cmd_[0] = b;
      cmd_idx_ = 1;
      return;
    }

    if (cmd_idx_ == 0) {
      if (tx_pos_ < tx_buf_.size()) return;
      if ((b & 0xC0u) == 0x40u) {
        cmd_[0] = b;
        cmd_idx_ = 1;
      }
      return;
    }

    cmd_[cmd_idx_++] = b;
    if (cmd_idx_ == 6) {
      cmd_idx_ = 0;
      handle_command();
    }
  }

  void handle_command() {
    uint8_t op = static_cast<uint8_t>(cmd_[0] & 0x3Fu);
    uint32_t arg = (static_cast<uint32_t>(cmd_[1]) << 24) |
                   (static_cast<uint32_t>(cmd_[2]) << 16) |
                   (static_cast<uint32_t>(cmd_[3]) << 8) |
                   static_cast<uint32_t>(cmd_[4]);
    bool was_app = app_cmd_;
    app_cmd_ = false;
    uint8_t r1_cur = idle_ ? 0x01u : 0x00u;

    tx_buf_.clear();
    tx_pos_ = 0;

    if (was_app) {
      if (op == 41) {  // ACMD41: SD_SEND_OP_COND
        idle_ = false;
        tx_buf_.push_back(0x00);
        return;
      }
      if (op == 51) {  // ACMD51: SEND_SCR
        uint8_t scr[8] = {0x02, 0x35, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00};
        tx_buf_.push_back(0x00);
        queue_packet(scr, sizeof(scr));
        return;
      }
      tx_buf_.push_back(static_cast<uint8_t>(r1_cur | 0x04u));
      return;
    }

    switch (op) {
      case 0:  // CMD0: GO_IDLE_STATE
        idle_ = true;
        multi_read_ = false;
        tx_buf_.push_back(0x01);
        break;
      case 8:  // CMD8: SEND_IF_COND
        tx_buf_.push_back(0x01);
        tx_buf_.push_back(0x00);
        tx_buf_.push_back(0x00);
        tx_buf_.push_back(0x01);
        tx_buf_.push_back(static_cast<uint8_t>(arg & 0xFFu));
        break;
      case 9: {  // CMD9: SEND_CSD (CSD Structure v2.0 for SDHC)
        uint64_t c_size = (total_sectors_ > 1024ull) ? ((total_sectors_ / 1024ull) - 1ull) : 1ull;
        if (c_size > 0x3FFFFFull) c_size = 0x3FFFFFull;
        uint8_t csd[16] = {
            0x40, 0x0E, 0x00, 0x32, 0x5B, 0x59, 0x00,
            static_cast<uint8_t>((c_size >> 16) & 0x3Fu),
            static_cast<uint8_t>((c_size >> 8) & 0xFFu),
            static_cast<uint8_t>(c_size & 0xFFu),
            0x7F, 0x80, 0x0A, 0x40, 0x00, 0x01};
        csd[15] = sd_crc7(csd, 15);
        tx_buf_.push_back(0x00);
        queue_packet(csd, sizeof(csd));
        break;
      }
      case 10: {  // CMD10: SEND_CID
        uint8_t cid[16] = {0x03, 'N', 'X', 'N', 'X', '4', 'S', 'D',
                           0x10, 0x12, 0x34, 0x56, 0x78, 0x01, 0x6B, 0x01};
        cid[15] = sd_crc7(cid, 15);
        tx_buf_.push_back(0x00);
        queue_packet(cid, sizeof(cid));
        break;
      }
      case 12:  // CMD12: STOP_TRANSMISSION
        multi_read_ = false;
        tx_buf_.push_back(0xFF);  // 1 stuff byte
        tx_buf_.push_back(0x00);  // R1 OK
        break;
      case 13:  // CMD13: SEND_STATUS (R2 = 2 bytes)
        tx_buf_.push_back(r1_cur);
        tx_buf_.push_back(0x00);
        break;
      case 16:  // CMD16: SET_BLOCKLEN
        tx_buf_.push_back(r1_cur);
        break;
      case 17: {  // CMD17: READ_SINGLE_BLOCK
        uint8_t sec[512];
        read_sector(arg, sec);
        tx_buf_.push_back(0x00);
        queue_packet(sec, sizeof(sec));
        break;
      }
      case 18:  // CMD18: READ_MULTIPLE_BLOCK
        multi_read_ = true;
        multi_lba_ = arg;
        tx_buf_.push_back(0x00);
        break;
      case 24:  // CMD24: WRITE_BLOCK
        wr_multi_ = false;
        wr_lba_ = arg;
        wr_state_ = WrState::WAIT_TOKEN;
        tx_buf_.push_back(0x00);
        break;
      case 25:  // CMD25: WRITE_MULTIPLE_BLOCK
        wr_multi_ = true;
        wr_lba_ = arg;
        wr_state_ = WrState::WAIT_TOKEN;
        tx_buf_.push_back(0x00);
        break;
      case 55:  // CMD55: APP_CMD
        app_cmd_ = true;
        tx_buf_.push_back(r1_cur);
        break;
      case 58:  // CMD58: READ_OCR (CCS=1 SDHC, 3.3V, busy=1)
        tx_buf_.push_back(r1_cur);
        tx_buf_.push_back(0xC0);
        tx_buf_.push_back(0xFF);
        tx_buf_.push_back(0x80);
        tx_buf_.push_back(0x00);
        break;
      case 59:  // CMD59: CRC_ON_OFF
        tx_buf_.push_back(r1_cur);
        break;
      default:
        tx_buf_.push_back(static_cast<uint8_t>(r1_cur | 0x04u));
        break;
    }
  }

  std::fstream file_;
  bool attached_ = false;
  bool read_only_ = false;
  uint64_t total_sectors_ = 0;

  uint8_t sck_prev_ = 0;
  uint8_t miso_ = 1;
  uint8_t rx_byte_ = 0xFF;
  uint8_t tx_byte_ = 0xFF;
  int bit_cnt_ = 0;

  uint8_t cmd_[6]{};
  int cmd_idx_ = 0;
  bool idle_ = true;
  bool app_cmd_ = false;

  std::vector<uint8_t> tx_buf_;
  size_t tx_pos_ = 0;
  bool multi_read_ = false;
  uint64_t multi_lba_ = 0;

  WrState wr_state_ = WrState::IDLE;
  bool wr_multi_ = false;
  uint64_t wr_lba_ = 0;
  uint8_t wr_buf_[512]{};
  int wr_cnt_ = 0;
};

// ---- 串口主机 -> SoC (uart_rxd) 串行发送器 ----
class UartHostTx {
public:
  explicit UartHostTx(uint32_t bit_cycles) : bit_cycles_(bit_cycles ? bit_cycles : 1u) {}

  void push(uint8_t c) { queue_.push_back(c); }

  uint8_t step() {
    if (!busy_) {
      if (queue_.empty()) return 1;
      uint8_t ch = queue_.front();
      queue_.pop_front();
      // 1 start(0) + 8 data + 1 stop(1)
      shift_ = static_cast<uint16_t>((1u << 9) | (static_cast<uint16_t>(ch) << 1) | 0u);
      bits_left_ = 10;
      cyc_left_ = bit_cycles_;
      busy_ = true;
    }
    uint8_t line = static_cast<uint8_t>(shift_ & 1u);
    if (--cyc_left_ == 0) {
      shift_ >>= 1;
      if (--bits_left_ == 0) {
        busy_ = false;
      } else {
        cyc_left_ = bit_cycles_;
      }
    }
    return line;
  }

private:
  uint32_t bit_cycles_;
  std::deque<uint8_t> queue_;
  bool busy_ = false;
  uint16_t shift_ = 0x3FF;
  int bits_left_ = 0;
  uint32_t cyc_left_ = 0;
};

static bool load_binary_to_ram(const std::string &path, std::vector<uint32_t> &ram, uint32_t load_addr) {
  if (load_addr < SOC_RAM_BASE) return false;
  uint64_t off = load_addr - SOC_RAM_BASE;
  std::ifstream f(path, std::ios::binary | std::ios::ate);
  if (!f.is_open()) return false;
  std::streamoff sz = f.tellg();
  if (sz < 0 || off + static_cast<uint64_t>(sz) > ram.size() * 4ull) return false;
  f.seekg(0, std::ios::beg);
  f.read(reinterpret_cast<char *>(ram.data()) + off, sz);
  return true;
}

static void print_usage(const char *prog) {
  std::fprintf(stderr,
               "Usage: %s [options]\n"
               "  --rom <hex>         BootROM .hex file (default: ../../sw/bootrom_linux/bootrom_linux.hex)\n"
               "  --sd <img_file>     Attach host SDHC image file (read-write ext4/swap supported)\n"
               "  --sd-ro             Open SDHC image read-only\n"
               "  --ram-bin <bin>     Optional binary to preload into DDR2\n"
               "  --ram-addr <hex>    Preload DDR2 address (default: 0x80000000)\n"
               "  --dtb <dtb>         Optional DTB binary to preload into DDR2\n"
               "  --dtb-addr <hex>    Preload DTB address (default: 0x87000000)\n"
               "  --ram-mb <N>        Simulated DDR2 size in MiB (default: 128)\n"
               "  --ram-lat <N>       Simulated DDR2 latency in cycles (default: 1)\n"
               "  --baud <hz>         Host->SoC UART RX baud rate @ 100MHz (default: 115200)\n"
               "  --max-cycles <N>    Stop after N cycles (0 = unlimited)\n"
               "  --tohost <hex>      Optional bare-metal tohost exit address (e.g. 0x8003f000)\n"
               "  --fb-dump <ppm>     Dump 640x480 RGB565 VGA framebuffer (vga_fb_base) to PPM on exit\n"
               "  --no-tty            Disable interactive raw stdin\n",
               prog);
}

static bool dump_fb_ppm(const std::string &path, const std::vector<uint32_t> &ram, uint32_t fb_base) {
  if (fb_base < SOC_RAM_BASE) return false;
  uint64_t off = fb_base - SOC_RAM_BASE;
  constexpr uint32_t W = 640, H = 480;
  if (off + static_cast<uint64_t>(W) * H * 2ull > ram.size() * 4ull) return false;
  std::ofstream f(path, std::ios::binary);
  if (!f.is_open()) return false;
  f << "P6\n" << W << " " << H << "\n255\n";
  const auto *bytes = reinterpret_cast<const uint8_t *>(ram.data()) + off;
  std::vector<uint8_t> row(W * 3);
  for (uint32_t y = 0; y < H; ++y) {
    for (uint32_t x = 0; x < W; ++x) {
      size_t p = (static_cast<size_t>(y) * W + x) * 2;
      uint16_t rgb565 = static_cast<uint16_t>(bytes[p]) | (static_cast<uint16_t>(bytes[p + 1]) << 8);
      uint8_t r = static_cast<uint8_t>(((rgb565 >> 11) & 0x1Fu) * 255u / 31u);
      uint8_t g = static_cast<uint8_t>(((rgb565 >> 5)  & 0x3Fu) * 255u / 63u);
      uint8_t b = static_cast<uint8_t>(( rgb565        & 0x1Fu) * 255u / 31u);
      row[x * 3 + 0] = r;
      row[x * 3 + 1] = g;
      row[x * 3 + 2] = b;
    }
    f.write(reinterpret_cast<const char *>(row.data()), static_cast<std::streamsize>(row.size()));
  }
  return true;
}

int main(int argc, char **argv) {
  std::string rom_path = "../../sw/bootrom_linux/bootrom_linux.hex";
  std::string sd_path;
  bool sd_ro = false;
  std::string ram_bin_path;
  uint32_t ram_bin_addr = SOC_RAM_BASE;
  std::string dtb_path;
  uint32_t dtb_addr = 0x87000000u;
  uint32_t ram_mb = 128;
  uint32_t ram_lat = 1;
  uint32_t uart_baud = 115200;
  uint64_t max_cycles = 0;
  uint32_t tohost_addr = 0;
  std::string fb_dump_path;
  bool use_tty = true;

  std::vector<std::string> verilator_args;
  verilator_args.push_back(argv[0]);
  bool saw_plus_rom = false;

  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    auto need = [&](const char *opt) -> std::string {
      if (i + 1 >= argc) {
        std::fprintf(stderr, "Missing value for %s\n", opt);
        std::exit(2);
      }
      return argv[++i];
    };
    if (a == "-h" || a == "--help") {
      print_usage(argv[0]);
      return 0;
    } else if (a == "--rom") {
      rom_path = need("--rom");
    } else if (a == "--sd") {
      sd_path = need("--sd");
    } else if (a == "--sd-ro") {
      sd_ro = true;
    } else if (a == "--ram-bin") {
      ram_bin_path = need("--ram-bin");
    } else if (a == "--ram-addr") {
      ram_bin_addr = static_cast<uint32_t>(std::stoul(need("--ram-addr"), nullptr, 0));
    } else if (a == "--dtb") {
      dtb_path = need("--dtb");
    } else if (a == "--dtb-addr") {
      dtb_addr = static_cast<uint32_t>(std::stoul(need("--dtb-addr"), nullptr, 0));
    } else if (a == "--ram-mb") {
      ram_mb = static_cast<uint32_t>(std::stoul(need("--ram-mb"), nullptr, 0));
    } else if (a == "--ram-lat") {
      ram_lat = static_cast<uint32_t>(std::stoul(need("--ram-lat"), nullptr, 0));
    } else if (a == "--baud") {
      uart_baud = static_cast<uint32_t>(std::stoul(need("--baud"), nullptr, 0));
    } else if (a == "--max-cycles") {
      max_cycles = std::stoull(need("--max-cycles"), nullptr, 0);
    } else if (a == "--tohost") {
      tohost_addr = static_cast<uint32_t>(std::stoul(need("--tohost"), nullptr, 0));
    } else if (a == "--fb-dump") {
      fb_dump_path = need("--fb-dump");
    } else if (a == "--no-tty") {
      use_tty = false;
    } else if (a.rfind("+rom=", 0) == 0) {
      saw_plus_rom = true;
      verilator_args.push_back(a);
    } else if (!a.empty() && a[0] == '+') {
      verilator_args.push_back(a);
    } else {
      std::fprintf(stderr, "Unknown option: %s\n", a.c_str());
      print_usage(argv[0]);
      return 2;
    }
  }

  if (!saw_plus_rom && !rom_path.empty()) {
    verilator_args.push_back("+rom=" + rom_path);
  }
  std::vector<char *> v_argv;
  v_argv.reserve(verilator_args.size());
  for (auto &s : verilator_args) v_argv.push_back(s.data());
  Verilated::commandArgs(static_cast<int>(v_argv.size()), v_argv.data());

  // 分配 DDR2 主存
  uint64_t ram_bytes = static_cast<uint64_t>(ram_mb) * 1024ull * 1024ull;
  std::vector<uint32_t> ram(ram_bytes / 4ull, 0);
  if (!ram_bin_path.empty()) {
    if (!load_binary_to_ram(ram_bin_path, ram, ram_bin_addr)) {
      std::fprintf(stderr, "[verilator] Failed to load --ram-bin %s at 0x%08x\n",
                   ram_bin_path.c_str(), ram_bin_addr);
      return 1;
    }
    std::fprintf(stderr, "[verilator] Preloaded %s -> 0x%08x\n", ram_bin_path.c_str(), ram_bin_addr);
  }
  if (!dtb_path.empty()) {
    if (!load_binary_to_ram(dtb_path, ram, dtb_addr)) {
      std::fprintf(stderr, "[verilator] Failed to load --dtb %s at 0x%08x\n",
                   dtb_path.c_str(), dtb_addr);
      return 1;
    }
    std::fprintf(stderr, "[verilator] Preloaded DTB %s -> 0x%08x\n", dtb_path.c_str(), dtb_addr);
  }

  SpiSdCard sd_card;
  if (!sd_path.empty()) {
    if (!sd_card.open_image(sd_path, sd_ro)) {
      std::fprintf(stderr, "[verilator] Failed to open SD image: %s\n", sd_path.c_str());
      return 1;
    }
    std::fprintf(stderr, "[verilator] Attached SDHC %s (%llu sectors / %.2f MiB, %s)\n",
                 sd_path.c_str(),
                 static_cast<unsigned long long>(sd_card.total_sectors()),
                 static_cast<double>(sd_card.total_sectors()) / 2048.0,
                 sd_ro ? "RO" : "RW");
  }

  std::signal(SIGINT, handle_signal);
  std::signal(SIGTERM, handle_signal);
  RawTerminal term;
  if (use_tty) {
    term.enable();
    std::fprintf(stderr, "[verilator] Interactive UART console active (press Ctrl-A then x to quit)\n");
  }

  auto *top = new Vrv32_soc();
  top->clk = 0;
  top->rst = 1;
  top->ram_ack = 0;
  top->ram_rdata = 0;
  top->ram_err = 0;
  top->uart_rxd = 1;
  top->spi_miso = 1;
  top->sd_cd_n = sd_card.attached() ? 0 : 1;
  top->vga_clk = 0;
  top->vga_rst = 1;
  top->vga_dma_underrun = 0;
  top->vga_px_rgb565 = 0;
  top->cam_pclk = 0;
  top->cam_vsync = 0;
  top->cam_href = 0;
  top->cam_d = 0;
  top->cam_sio_d_in = 1;
  top->cam_stream_rd_en = 0;
  top->cam_dma_done_tgl = 0;
  top->cam_dma_last_buf = 0;
  top->cam_dma_ovf_tgl = 0;
  top->cam_dma_busy = 0;
  top->gpio_in = 0;
  top->ps2_clk_i = 1;
  top->ps2_dat_i = 1;
  top->ext_irq_in = 0;

  // 100 MHz 主频对应串口位周期 (Linux ns16550a 115200 -> 16*54 = 864 cycles)
  uint32_t uart_bit_cyc = (uart_baud > 0) ? (100000000u / uart_baud) : 864u;
  UartHostTx host_uart_tx(uart_bit_cyc);

  // 可配延迟 DDR2 状态
  bool ram_pending = false;
  uint32_t ram_wait = 0;
  bool ram_p_we = false;
  uint32_t ram_p_addr = 0;
  uint32_t ram_p_wdata = 0;
  uint8_t ram_p_wstrb = 0;
  bool ctrl_a_seen = false;

  uint64_t cycles = 0;
  int exit_code = 0;

  // 初始 eval 稳定 clk=0 组合逻辑
  top->eval();

  while (!Verilated::gotFinish() && !g_stop_requested) {
    if (cycles == 10) {
      top->rst = 0;
      top->vga_rst = 0;
      top->eval();
    }

    // 1) 上升沿前采样 DUT 全部输出 (严格等价 Verilog always @(posedge clk) 的 NBA 语义)
    const bool     in_rst      = (top->rst != 0);
    const bool     cur_ram_req = (top->ram_req != 0);
    const bool     cur_ram_we  = (top->ram_we != 0);
    const uint32_t cur_ram_a   = top->ram_addr;
    const uint32_t cur_ram_wd  = top->ram_wdata;
    const uint8_t  cur_ram_ws  = top->ram_wstrb;
    const bool     cur_ram_ack = (top->ram_ack != 0);
    const bool     cur_tx_p    = (top->uart_tx_pulse != 0);
    const uint8_t  cur_tx_b    = top->uart_tx_byte;
    const uint8_t  cur_cs_n    = top->spi_cs_n;
    const uint8_t  cur_sck     = top->spi_sck;
    const uint8_t  cur_mosi    = top->spi_mosi;

    // 2) 时钟上升沿: DUT 锁存上一拍准备好的输入
    top->clk = 1;
    top->eval();

    // 3) 推进外部设备与下一拍输入 (等价 Verilog 非阻塞赋值 <=)
    top->sd_cd_n = sd_card.attached() ? 0 : 1;
    top->uart_rxd = host_uart_tx.step();

    if (in_rst) {
      top->ram_ack = 0;
      top->ram_rdata = 0;
      top->ram_err = 0;
      top->spi_miso = 1;
      ram_pending = false;
      ram_wait = 0;
    } else {
      if (cur_tx_p) {
        std::putchar(static_cast<int>(cur_tx_b));
        std::fflush(stdout);
      }

      top->spi_miso = sd_card.step(cur_cs_n, cur_sck, cur_mosi);

      // DDR2 行为存储响应 (单周期或多周期延迟，严格按 cur_ram_req && !cur_ram_ack 避免重采样)
      auto complete_ram = [&](bool we, uint32_t addr, uint32_t wdata, uint8_t wstrb) {
        top->ram_ack = 1;
        uint64_t off = (addr >= SOC_RAM_BASE) ? (addr - SOC_RAM_BASE) : ram_bytes;
        if (off + 4ull > ram_bytes) {
          top->ram_err = 1;
          top->ram_rdata = 0;
        } else {
          uint64_t idx = off >> 2;
          if (we) {
            uint32_t w = ram[idx];
            if (wstrb & 0x1u) w = (w & 0xFFFFFF00u) | (wdata & 0x000000FFu);
            if (wstrb & 0x2u) w = (w & 0xFFFF00FFu) | (wdata & 0x0000FF00u);
            if (wstrb & 0x4u) w = (w & 0xFF00FFFFu) | (wdata & 0x00FF0000u);
            if (wstrb & 0x8u) w = (w & 0x00FFFFFFu) | (wdata & 0xFF000000u);
            ram[idx] = w;
            top->ram_rdata = 0;
          } else {
            top->ram_rdata = ram[idx];
          }
        }
      };

      top->ram_ack = 0;
      top->ram_err = 0;
      if (ram_pending) {
        if (ram_wait <= 1) {
          ram_pending = false;
          complete_ram(ram_p_we, ram_p_addr, ram_p_wdata, ram_p_wstrb);
        } else {
          --ram_wait;
        }
      } else if (cur_ram_req && !cur_ram_ack) {
        if (ram_lat <= 1) {
          complete_ram(cur_ram_we, cur_ram_a, cur_ram_wd, cur_ram_ws);
        } else {
          ram_pending = true;
          ram_wait = ram_lat - 1u;
          ram_p_we = cur_ram_we;
          ram_p_addr = cur_ram_a;
          ram_p_wdata = cur_ram_wd;
          ram_p_wstrb = cur_ram_ws;
        }
      }

      // 每 1024 拍轮询一次主机键盘输入，避免频繁 syscall 拖慢仿真
      if (use_tty && ((cycles & 1023ull) == 0)) {
        uint8_t ch = 0;
        while (read(STDIN_FILENO, &ch, 1) == 1) {
          if (ctrl_a_seen) {
            ctrl_a_seen = false;
            if (ch == 'x' || ch == 'X') {
              g_stop_requested = 1;
              break;
            }
            host_uart_tx.push(0x01);
            host_uart_tx.push(ch);
          } else if (ch == 0x01) {  // Ctrl-A
            ctrl_a_seen = true;
          } else {
            host_uart_tx.push(ch);
          }
        }
      }

      if (tohost_addr >= SOC_RAM_BASE && (tohost_addr - SOC_RAM_BASE + 4ull) <= ram_bytes) {
        uint32_t th = ram[(tohost_addr - SOC_RAM_BASE) >> 2];
        if (th != 0) {
          std::fprintf(stderr, "\n[verilator] tohost(0x%08x) = %u at cycle %llu\n",
                       tohost_addr, th, static_cast<unsigned long long>(cycles));
          exit_code = (th == 1u) ? 0 : 1;
          break;
        }
      }
    }

    // 4) 时钟下降沿: 传播下一拍输入与 DUT 组合逻辑，供下次上升沿前采样
    top->clk = 0;
    top->eval();

    ++cycles;
    if (max_cycles > 0 && cycles >= max_cycles) {
      std::fprintf(stderr, "\n[verilator] Reached --max-cycles=%llu (pc=0x%08x)\n",
                   static_cast<unsigned long long>(max_cycles), top->dbg_pc);
      break;
    }
  }

  if (!fb_dump_path.empty()) {
    uint32_t fb_addr = top->vga_fb_base ? top->vga_fb_base : 0x87F00000u;
    if (dump_fb_ppm(fb_dump_path, ram, fb_addr)) {
      std::fprintf(stderr, "[verilator] Dumped 640x480 RGB565 framebuffer (0x%08x) -> %s\n",
                   fb_addr, fb_dump_path.c_str());
    } else {
      std::fprintf(stderr, "[verilator] Failed to dump framebuffer (0x%08x) -> %s\n",
                   fb_addr, fb_dump_path.c_str());
    }
  }

  top->final();
  delete top;
  term.restore();
  std::fprintf(stderr, "\n[verilator] Exited after %llu cycles (exit_code=%d)\n",
               static_cast<unsigned long long>(cycles), exit_code);
  return exit_code;
}
