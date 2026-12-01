#include <stdio.h>
#include <stdlib.h>
#include <libfdt.h>

int main(int argc, char **argv)
{
    if (argc != 2) return 1;
    FILE *input = fopen(argv[1], "rb");
    if (!input) return 2;
    fseek(input, 0, SEEK_END);
    long length = ftell(input);
    rewind(input);
    void *data = malloc(length);
    if (!data || fread(data, 1, length, input) != (size_t)length) return 3;
    fclose(input);
    if (fdt_check_header(data)) return 4;
    int node = fdt_path_offset(data, "/soc/serial@10000000");
    printf("UART node offset=%x\n", node);
    const char *names[] = {"reg", "reg-shift", "reg-io-width", "clock-frequency", "current-speed"};
    for (unsigned int index = 0; index < sizeof(names) / sizeof(names[0]); index++) {
        int size;
        const fdt32_t *value = fdt_getprop(data, node, names[index], &size);
        if (!value) return 5;
        printf("%s:", names[index]);
        for (int cell = 0; cell < size / 4; cell++) printf(" %08x", fdt32_to_cpu(value[cell]));
        putchar('\n');
    }
    free(data);
    return 0;
}
