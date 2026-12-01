/* ============================================================================
 * gpio_probe.c — 板载自托管 C (shecc / cc) 29-bit GPIO 按键/开关读取例程
 * ----------------------------------------------------------------------------
 * 通过 Linux sysfs (/sys/class/gpio) 读取 Nexys 4 DDR 拨码开关 SW[0..3] 与
 * 5 向按键 BTNC/U/L/R/D (Pin 24..28)，并闪灯测试 LED[0]。
 * 在板载 Shell 上直接编译运行:
 *   cc -o gpio_probe /root/examples/gpio_probe.c
 *   ./gpio_probe
 * ============================================================================ */

#ifndef __SHECC__
#include <stdio.h>
#include <string.h>
#endif

int write_text(const char *path, const char *text)
{
    FILE *f = fopen(path, "w");
    if (!f)
        return -1;
    fwrite(text, 1, strlen(text), f);
    fclose(f);
    return 0;
}

int read_pin_val(int gpio_num)
{
    char path[64];
    char buf[8];
    FILE *f;
    int n;
    sprintf(path, "/sys/class/gpio/gpio%d/value", gpio_num);
    f = fopen(path, "r");
    if (!f)
        return -1;
    n = fread(buf, 1, 4, f);
    fclose(f);
    if (n <= 0)
        return -1;
    return buf[0] - '0';
}

int main()
{
    int base = 483; /* Linux 6.6 ARCH_NR_GPIOS=512 (512-29=483); 兼容 1024-29=995 与 0 */
    char num_str[16];
    char dir_path[64];
    char val_path[64];
    char buf[16];
    FILE *f;
    int i;

    f = fopen("/sys/class/gpio/gpiochip483/base", "r");
    if (!f)
        f = fopen("/sys/class/gpio/gpiochip995/base", "r");
    if (!f)
        f = fopen("/sys/class/gpio/gpiochip0/base", "r");
    if (f) {
        int n = fread(buf, 1, 12, f);
        fclose(f);
        if (n > 0) {
            int parsed = 0;
            for (i = 0; i < n; i += 1) {
                if (buf[i] >= '0' && buf[i] <= '9')
                    parsed = parsed * 10 + (buf[i] - '0');
            }
            base = parsed;
        }
    }

    printf("[gpio_probe] gpiochip base = %d (29 pins: LED0..15, SW16..23, BTN24..28)\n", base);

    /* 导出 LED0 并闪亮一次 */
    sprintf(num_str, "%d", base + 0);
    write_text("/sys/class/gpio/export", num_str);
    sprintf(dir_path, "/sys/class/gpio/gpio%d/direction", base + 0);
    sprintf(val_path, "/sys/class/gpio/gpio%d/value", base + 0);
    write_text(dir_path, "out");
    write_text(val_path, "1");
    printf("  LED[0] -> ON\n");

    /* 导出并读取 SW[0..3] 与 5 向按键 BTNC/U/L/R/D */
    for (i = 16; i < 20; i += 1) {
        sprintf(num_str, "%d", base + i);
        write_text("/sys/class/gpio/export", num_str);
        printf("  SW[%d]  = %d\n", i - 16, read_pin_val(base + i));
    }
    for (i = 24; i < 29; i += 1) {
        sprintf(num_str, "%d", base + i);
        write_text("/sys/class/gpio/export", num_str);
        printf("  BTN[%d] = %d  (0=C,1=U,2=L,3=R,4=D)\n", i - 24, read_pin_val(base + i));
    }
    return 0;
}
