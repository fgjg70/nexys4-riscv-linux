/* ============================================================================
 * hello.c — 板载自托管 C 编译器 (shecc / cc) 入门例程
 * ----------------------------------------------------------------------------
 * 在 Nexys 4 DDR Linux Shell 上直接执行 (无需 PC):
 *   cc -o hello /root/examples/hello.c
 *   ./hello
 * 也完全兼容标准 GCC (gcc -O2 -o hello hello.c)
 * ============================================================================ */

#ifndef __SHECC__
#include <stdio.h>
#endif

int fib(int n)
{
    int a = 0;
    int b = 1;
    int i;
    for (i = 0; i < n; i += 1) {
        int next = a + b;
        a = b;
        b = next;
    }
    return a;
}

int is_prime(int n)
{
    int d;
    if (n < 2)
        return 0;
    for (d = 2; d * d <= n; d += 1) {
        if ((n % d) == 0)
            return 0;
    }
    return 1;
}

int main()
{
    int i;
    int count = 0;

    printf("=============================================\n");
    printf("  Hello from Nexys 4 DDR Self-Hosted C!\n");
    printf("=============================================\n");

    printf("Fibonacci(0..15): ");
    for (i = 0; i < 16; i += 1) {
        printf("%d ", fib(i));
    }
    printf("\n");

    for (i = 2; i <= 2000; i += 1) {
        if (is_prime(i))
            count += 1;
    }
    printf("Primes in [2..2000] = %d (expected 303)\n", count);
    return 0;
}
