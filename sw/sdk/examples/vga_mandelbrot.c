/* ============================================================================
 * vga_mandelbrot.c — 板载自托管 C (shecc / cc) 定点曼德布洛特分形 VGA 渲染器
 * ----------------------------------------------------------------------------
 * 纯整数 12-bit 定点运算 (零浮点、零外部库)，直接渲染 800x600 RGB565 彩色分形至 /dev/fb0!
 * 在 Nexys 4 DDR Linux Shell 上脱机编译运行:
 *   cc -o mandel /root/examples/vga_mandelbrot.c
 *   ./mandel
 * ============================================================================ */

#ifndef __SHECC__
#include <stdio.h>
#endif

int pack_rgb565(int r, int g, int b)
{
    int r5 = (r >> 3) & 31;
    int g6 = (g >> 2) & 63;
    int b5 = (b >> 3) & 31;
    return (r5 << 11) | (g6 << 5) | b5;
}

int main()
{
    FILE *fb = fopen("/dev/fb0", "w");
    char line[1600]; /* 800 像素 * 2 字节 (RGB565 小端) */
    int py;
    int px;

    if (!fb) {
        printf("ERROR: cannot open /dev/fb0\n");
        return 1;
    }

    printf("[mandel] Rendering 800x600 RGB565 Mandelbrot on RV32IMA...\n");

    /* 固定小数点尺度: 1.0 == 4096 (1 << 12) */
    for (py = 0; py < 600; py += 1) {
        int ci = -4915 + (py * 9830) / 600; /* [-1.20, +1.20] */
        for (px = 0; px < 800; px += 1) {
            int cr = -9011 + (px * 13107) / 800; /* [-2.20, +1.00] */
            int zr = 0;
            int zi = 0;
            int iter = 0;
            int col;

            while (iter < 48) {
                int zr2 = (zr * zr) >> 12;
                int zi2 = (zi * zi) >> 12;
                int nzi;
                if ((zr2 + zi2) > 16384) /* > 4.0 */
                    break;
                nzi = ((zr * zi) >> 11) + ci;
                zr = zr2 - zi2 + cr;
                zi = nzi;
                iter += 1;
            }

            if (iter == 48) {
                col = 0;
            } else {
                int r = (iter * 9) & 255;
                int g = (iter * 17 + 40) & 255;
                int b = (iter * 29 + 120) & 255;
                col = pack_rgb565(r, g, b);
            }
            line[px * 2]     = col & 255;
            line[px * 2 + 1] = (col >> 8) & 255;
        }
        fwrite(line, 1, 1600, fb);
    }

    fclose(fb);
    printf("[mandel] Done! Check your VGA monitor.\n");
    return 0;
}
