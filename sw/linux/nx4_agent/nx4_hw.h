/* ============================================================================
 * sw/linux/nx4_agent/nx4_hw.h — Nexys 4 DDR Hardware Tool Backend & Guardrails
 * ----------------------------------------------------------------------------
 * Maps 0x1000_4000 (GPIO LED[15:0]+SW[7:0]+BTN[4:0] + 8-digit 7-Seg) via
 * /dev/mem on RV32IMA Linux, with seamless host virtual-board fallback for PC
 * development & automated testing.
 * ============================================================================ */
#ifndef NX4_HW_H
#define NX4_HW_H

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __linux__
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>
#endif

#define NX4_GPIO_PHYS    0x10004000u
#define NX4_REG_DIROUT   0x00u
#define NX4_REG_DAT      0x04u
#define NX4_REG_RAW      0x08u
#define NX4_REG_SEG_VAL  0x0Cu
#define NX4_REG_SEG_CTRL 0x10u

typedef struct {
    int               live;      /* 1 = real /dev/mem MMIO, 0 = host virtual board */
    volatile uint8_t *gpio_mmio;
    int               mem_fd;
    uint16_t          sim_led;
    uint8_t           sim_sw;
    uint8_t           sim_btn;
    uint32_t          sim_seg;
    int               sim_seg_en;
} nx4_hw_t;

static void nx4_hw_init(nx4_hw_t *hw) {
    memset(hw, 0, sizeof(*hw));
    hw->mem_fd     = -1;
    hw->sim_led    = 0x0007u;      /* DDR2 cal + MMCM lock + heartbeat */
    hw->sim_sw     = 0x05u;
    hw->sim_btn    = 0x00u;
    hw->sim_seg    = 0x80400000u;  /* Linux kernel PC */
    hw->sim_seg_en = 0;

#ifdef __linux__
    int fd = open("/dev/mem", O_RDWR | O_SYNC);
    if (fd >= 0) {
        void *m = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, (off_t)NX4_GPIO_PHYS);
        if (m != MAP_FAILED) {
            hw->live = 1;
            hw->mem_fd = fd;
            hw->gpio_mmio = (volatile uint8_t *)m;
            return;
        }
        close(fd);
    }
#endif
}

static void nx4_hw_close(nx4_hw_t *hw) {
#ifdef __linux__
    if (hw->live && hw->gpio_mmio) {
        munmap((void *)hw->gpio_mmio, 4096);
        hw->gpio_mmio = NULL;
    }
    if (hw->mem_fd >= 0) {
        close(hw->mem_fd);
        hw->mem_fd = -1;
    }
#endif
    hw->live = 0;
}

static void nx4_hw_set_led(nx4_hw_t *hw, uint16_t mask, int auto_diag) {
    if (hw->live) {
        volatile uint32_t *dirout = (volatile uint32_t *)(hw->gpio_mmio + NX4_REG_DIROUT);
        volatile uint32_t *dat    = (volatile uint32_t *)(hw->gpio_mmio + NX4_REG_DAT);
        if (auto_diag) {
            *dirout &= ~0xFFFFu;
        } else {
            *dat = (*dat & ~0xFFFFu) | (uint32_t)mask;
            *dirout |= 0xFFFFu;
        }
    } else {
        hw->sim_led = auto_diag ? 0x0007u : mask;
    }
}

static void nx4_hw_set_seg(nx4_hw_t *hw, uint32_t val, int sw_en) {
    if (hw->live) {
        volatile uint32_t *seg_val  = (volatile uint32_t *)(hw->gpio_mmio + NX4_REG_SEG_VAL);
        volatile uint32_t *seg_ctrl = (volatile uint32_t *)(hw->gpio_mmio + NX4_REG_SEG_CTRL);
        if (sw_en) {
            *seg_val  = val;
            *seg_ctrl = 1u;
        } else {
            *seg_ctrl = 0u;
        }
    } else {
        hw->sim_seg_en = sw_en;
        if (sw_en) hw->sim_seg = val;
        else       hw->sim_seg = 0x80400000u;
    }
}

static void nx4_hw_read_state(const nx4_hw_t *hw, uint16_t *led, uint8_t *sw,
                              uint8_t *btn, uint32_t *seg_val, int *seg_sw_en) {
    if (hw->live) {
        uint32_t dat  = *(const volatile uint32_t *)(hw->gpio_mmio + NX4_REG_DAT);
        uint32_t raw  = *(const volatile uint32_t *)(hw->gpio_mmio + NX4_REG_RAW);
        uint32_t sval = *(const volatile uint32_t *)(hw->gpio_mmio + NX4_REG_SEG_VAL);
        uint32_t sctl = *(const volatile uint32_t *)(hw->gpio_mmio + NX4_REG_SEG_CTRL);
        *led       = (uint16_t)(dat & 0xFFFFu);
        *sw        = (uint8_t)((raw >> 16) & 0xFFu);
        *btn       = (uint8_t)((raw >> 24) & 0x1Fu);
        *seg_val   = sval;
        *seg_sw_en = (int)(sctl & 1u);
    } else {
        *led       = hw->sim_led;
        *sw        = hw->sim_sw;
        *btn       = hw->sim_btn;
        *seg_val   = hw->sim_seg;
        *seg_sw_en = hw->sim_seg_en;
    }
}

/* Safe read-only Linux shell allowlist (auto-approved; everything else requires confirm modal) */
static int nx4_shell_is_safe_readonly(const char *cmd) {
    while (*cmd == ' ' || *cmd == '\t') cmd++;
    /* Block shell metacharacters that could chain mutating commands */
    for (const char *p = cmd; *p; p++) {
        if (*p == ';' || *p == '&' || *p == '|' || *p == '>' || *p == '`' || *p == '$')
            return 0;
    }
    static const char *const safe_cmds[] = {
        "uname", "free", "uptime", "ps", "ls", "cat", "pwd", "date",
        "df", "id", "echo", "head", "tail", "wc", "dmesg", "whoami", NULL
    };
    for (int i = 0; safe_cmds[i]; i++) {
        size_t n = strlen(safe_cmds[i]);
        if (strncmp(cmd, safe_cmds[i], n) == 0 &&
            (cmd[n] == 0 || cmd[n] == ' ' || cmd[n] == '\t')) {
            return 1;
        }
    }
    return 0;
}

static int nx4_run_shell(const char *cmd, char *out, size_t out_sz) {
    if (!cmd || !cmd[0]) {
        snprintf(out, out_sz, "empty command");
        return -1;
    }
#ifdef _WIN32
    /* On Windows host testing, simulate common Linux inspection commands cleanly */
    if (strncmp(cmd, "free", 4) == 0) {
        snprintf(out, out_sz, "total: 115 MB | used: 14 MB | free: 90 MB | available: 89 MB");
        return 0;
    }
    if (strncmp(cmd, "uname", 5) == 0) {
        snprintf(out, out_sz, "Linux nexys4-rv32 6.19.5 #1 riscv32 GNU/Linux (100 MHz)");
        return 0;
    }
    if (strncmp(cmd, "uptime", 6) == 0) {
        snprintf(out, out_sz, "up 0:12, load average: 0.08, 0.05, 0.01");
        return 0;
    }
    FILE *fp = _popen(cmd, "r");
#else
    char wrapped[512];
    snprintf(wrapped, sizeof(wrapped), "%s 2>&1", cmd);
    FILE *fp = popen(wrapped, "r");
#endif
    if (!fp) {
        snprintf(out, out_sz, "failed to launch shell command");
        return -1;
    }
    size_t used = 0;
    while (used + 1 < out_sz) {
        size_t n = fread(out + used, 1, out_sz - 1 - used, fp);
        if (n == 0) break;
        used += n;
    }
    out[used] = 0;
    while (used > 0 && (out[used - 1] == '\n' || out[used - 1] == '\r')) out[--used] = 0;
#ifdef _WIN32
    return _pclose(fp);
#else
    int rc = pclose(fp);
    return (rc == 0) ? 0 : 1;
#endif
}

#endif /* NX4_HW_H */
