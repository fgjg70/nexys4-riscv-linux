#include <stdint.h>

static volatile uint32_t *const uart = (volatile uint32_t *)0x10000000u;
static uint32_t crc_table[256];

static uint8_t receive_byte(void) {
    while (!(uart[5] & 1u)) {}
    return (uint8_t)uart[0];
}

static void transmit_byte(uint8_t value) {
    while (!(uart[5] & 0x20u)) {}
    uart[0] = value;
}

static void transmit_text(const char *text) {
    while (*text) transmit_byte((uint8_t)*text++);
}

static uint32_t receive_word(void) {
    uint32_t value = receive_byte();
    value |= (uint32_t)receive_byte() << 8;
    value |= (uint32_t)receive_byte() << 16;
    value |= (uint32_t)receive_byte() << 24;
    return value;
}

static void set_divisor(uint32_t divisor) {
    while (!(uart[5] & 0x40u)) {}
    uart[3] = 0x83u;
    uart[0] = divisor;
    uart[1] = 0;
    uart[3] = 3u;
}

void main(void) {
    for (uint32_t index = 0; index < 256; index++) {
        uint32_t value = index;
        for (uint32_t bit = 0; bit < 8; bit++) value = (value >> 1) ^ ((value & 1u) ? 0xedb88320u : 0);
        crc_table[index] = value;
    }
    set_divisor(10);
    while (receive_byte() != '!') {}
    transmit_text("FAST_UART_READY 625000\r\n");
    for (;;) {
        if (receive_byte() != 'N') continue;
        if (receive_byte() != 'X') continue;
        if (receive_byte() != '4') continue;
        uint8_t command = receive_byte();
        if (command != 'U' && command != 'R' && command != 'M') continue;
        uint32_t address = receive_word();
        uint32_t length = receive_word();
        uint32_t entry = receive_word();
        uint32_t dtb = receive_word();
        uint32_t checksum = command != 'U' ? 0xffffffffu : 0;
        for (uint32_t offset = 0; offset < length; offset++) {
            if (command != 'U') {
                uint8_t value = *(volatile uint8_t *)(address + offset);
                if (command == 'M') transmit_byte(value);
                checksum = crc_table[(checksum ^ value) & 255u] ^ (checksum >> 8);
            } else {
                uint8_t value = receive_byte();
                *(volatile uint8_t *)(address + offset) = value;
                checksum += value;
            }
        }
        if (command != 'U') checksum ^= 0xffffffffu;
        for (uint32_t shift = 0; shift < 32; shift += 8) transmit_byte(checksum >> shift);
        if (entry && command == 'U') {
            set_divisor(0);
            while (receive_byte() != '?') {}
            transmit_text("\r\n[FAST] Jump to OpenSBI\r\n");
            __asm__ volatile("fence.i\nli a0, 0\nmv a1, %0\njalr zero, 0(%1)" :: "r"(dtb), "r"(entry) : "a0", "a1", "memory");
        }
    }
}
