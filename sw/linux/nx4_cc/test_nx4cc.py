"""Automated host test + RV32IM ELF execution & objdump verifier for nx4cc."""
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent
REPO = ROOT.parent.parent.parent
NX4CC = REPO / "build" / "nx4cc_host.exe"
OBJDUMP = Path(r"D:\software\tools\riscv-none-elf\xpack-riscv-none-elf-gcc-15.2.0-1\bin\riscv-none-elf-objdump.exe")


def s32(v):
    v &= 0xFFFFFFFF
    return v - 0x100000000 if (v & 0x80000000) else v


def sext(v, bits):
    m = 1 << (bits - 1)
    v &= (1 << bits) - 1
    return (v ^ m) - m


def run_rv32im_elf(elf_bytes, argv=("prog",)):
    """Tiny exact RV32IM Linux-ABI ELF32 interpreter to verify nx4cc outputs."""
    assert elf_bytes[:4] == b"\x7fELF", "bad ELF magic"
    assert elf_bytes[4] == 1 and elf_bytes[5] == 1, "not ELF32 LSB"
    e_type, e_mach = struct.unpack_from("<HH", elf_bytes, 16)
    e_entry, e_phoff = struct.unpack_from("<II", elf_bytes, 24)
    e_phentsz, e_phnum = struct.unpack_from("<HH", elf_bytes, 42)
    assert e_type == 2 and e_mach == 243, f"unexpected type={e_type} mach={e_mach}"
    assert e_entry == 0x00010080, f"unexpected entry=0x{e_entry:x}"
    assert e_phnum == 2

    mem = bytearray()
    # Sparse 4KB page dict for clean 32-bit virtual memory + MMIO tracking
    pages = {}

    def wr_bytes(va, data):
        for i, b in enumerate(data):
            a = (va + i) & 0xFFFFFFFF
            pg = a >> 12
            if pg not in pages:
                pages[pg] = bytearray(4096)
            pages[pg][a & 0xFFF] = b

    def rd_u8(va):
        va &= 0xFFFFFFFF
        pg = pages.get(va >> 12)
        return pg[va & 0xFFF] if pg is not None else 0

    def rd_u16(va):
        return rd_u8(va) | (rd_u8(va + 1) << 8)

    def rd_u32(va):
        return rd_u8(va) | (rd_u8(va + 1) << 8) | (rd_u8(va + 2) << 16) | (rd_u8(va + 3) << 24)

    def wr_u8(va, v):
        va &= 0xFFFFFFFF
        pg = va >> 12
        if pg not in pages:
            pages[pg] = bytearray(4096)
        pages[pg][va & 0xFFF] = v & 0xFF

    def wr_u16(va, v):
        wr_u8(va, v)
        wr_u8(va + 1, v >> 8)

    def wr_u32(va, v):
        wr_u8(va, v)
        wr_u8(va + 1, v >> 8)
        wr_u8(va + 2, v >> 16)
        wr_u8(va + 3, v >> 24)

    for i in range(e_phnum):
        off = e_phoff + i * e_phentsz
        p_type, p_off, p_va, _, p_fsz, p_msz, p_flg, p_aln = struct.unpack_from("<IIIIIIII", elf_bytes, off)
        assert p_type == 1
        assert (p_off & 0xFFF) == (p_va & 0xFFF), "ELF PT_LOAD page offset mismatch"
        assert p_aln == 4096
        wr_bytes(p_va, elf_bytes[p_off : p_off + p_fsz])
        if p_msz > p_fsz:
            wr_bytes(p_va + p_fsz, b"\x00" * (p_msz - p_fsz))

    # Build initial Linux stack: [argc, argv[0], ..., NULL]
    sp = 0x7FFF0000
    arg_vas = []
    for a in argv:
        enc = a.encode("utf-8") + b"\x00"
        sp -= (len(enc) + 3) & ~3
        wr_bytes(sp, enc)
        arg_vas.append(sp)
    sp = (sp - 4 * (len(arg_vas) + 2)) & ~15
    wr_u32(sp, len(arg_vas))
    for i, ava in enumerate(arg_vas):
        wr_u32(sp + 4 * (i + 1), ava)
    wr_u32(sp + 4 * (len(arg_vas) + 1), 0)

    regs = [0] * 32
    regs[2] = sp
    pc = e_entry
    stdout_buf = bytearray()
    gpio_log = []
    sleep_ms_log = []
    exit_code = None
    GPIO_VA = 0x50000000
    FB_VA = 0x60000000
    next_fd = 3
    cycles = 0

    for step in range(2_000_000):
        insn = rd_u32(pc)
        op = insn & 0x7F
        rd = (insn >> 7) & 0x1F
        f3 = (insn >> 12) & 0x7
        rs1 = (insn >> 15) & 0x1F
        rs2 = (insn >> 20) & 0x1F
        f7 = (insn >> 25) & 0x7F
        next_pc = (pc + 4) & 0xFFFFFFFF
        cycles += 1

        if op == 0x37:  # LUI
            regs[rd] = insn & 0xFFFFF000
        elif op == 0x17:  # AUIPC
            regs[rd] = (pc + (insn & 0xFFFFF000)) & 0xFFFFFFFF
        elif op == 0x6F:  # JAL
            imm = (((insn >> 31) & 1) << 20) | (((insn >> 12) & 0xFF) << 12) | (((insn >> 20) & 1) << 11) | (((insn >> 21) & 0x3FF) << 1)
            regs[rd] = next_pc
            next_pc = (pc + sext(imm, 21)) & 0xFFFFFFFF
        elif op == 0x67:  # JALR
            imm = sext(insn >> 20, 12)
            t = (regs[rs1] + imm) & 0xFFFFFFFE
            regs[rd] = next_pc
            next_pc = t
        elif op == 0x63:  # BRANCH
            imm = (((insn >> 31) & 1) << 12) | (((insn >> 7) & 1) << 11) | (((insn >> 25) & 0x3F) << 5) | (((insn >> 8) & 0xF) << 1)
            a, b = regs[rs1], regs[rs2]
            taken = (
                (f3 == 0 and a == b)
                or (f3 == 1 and a != b)
                or (f3 == 4 and s32(a) < s32(b))
                or (f3 == 5 and s32(a) >= s32(b))
                or (f3 == 6 and a < b)
                or (f3 == 7 and a >= b)
            )
            if taken:
                next_pc = (pc + sext(imm, 13)) & 0xFFFFFFFF
        elif op == 0x03:  # LOAD
            addr = (regs[rs1] + sext(insn >> 20, 12)) & 0xFFFFFFFF
            if f3 == 0:
                regs[rd] = sext(rd_u8(addr), 8) & 0xFFFFFFFF
            elif f3 == 1:
                regs[rd] = sext(rd_u16(addr), 16) & 0xFFFFFFFF
            elif f3 == 2:
                regs[rd] = rd_u32(addr)
            elif f3 == 4:
                regs[rd] = rd_u8(addr)
            elif f3 == 5:
                regs[rd] = rd_u16(addr)
            else:
                raise RuntimeError(f"bad load f3={f3} at 0x{pc:x}")
        elif op == 0x23:  # STORE
            imm = sext(((insn >> 25) << 5) | ((insn >> 7) & 0x1F), 12)
            addr = (regs[rs1] + imm) & 0xFFFFFFFF
            if f3 == 0:
                wr_u8(addr, regs[rs2])
            elif f3 == 1:
                wr_u16(addr, regs[rs2])
            elif f3 == 2:
                wr_u32(addr, regs[rs2])
                if GPIO_VA <= addr < GPIO_VA + 0x20:
                    gpio_log.append((addr - GPIO_VA, regs[rs2]))
            else:
                raise RuntimeError(f"bad store f3={f3} at 0x{pc:x}")
        elif op == 0x13:  # OP-IMM
            imm = sext(insn >> 20, 12)
            a = regs[rs1]
            sh = (insn >> 20) & 0x1F
            if f3 == 0:
                regs[rd] = (a + imm) & 0xFFFFFFFF
            elif f3 == 1:
                regs[rd] = (a << sh) & 0xFFFFFFFF
            elif f3 == 2:
                regs[rd] = 1 if s32(a) < imm else 0
            elif f3 == 3:
                regs[rd] = 1 if a < (imm & 0xFFFFFFFF) else 0
            elif f3 == 4:
                regs[rd] = (a ^ (imm & 0xFFFFFFFF)) & 0xFFFFFFFF
            elif f3 == 5:
                regs[rd] = ((s32(a) >> sh) & 0xFFFFFFFF) if (f7 & 0x20) else (a >> sh)
            elif f3 == 6:
                regs[rd] = (a | (imm & 0xFFFFFFFF)) & 0xFFFFFFFF
            elif f3 == 7:
                regs[rd] = (a & (imm & 0xFFFFFFFF)) & 0xFFFFFFFF
        elif op == 0x33:  # OP (RV32I + RV32M)
            a, b = regs[rs1], regs[rs2]
            if f7 == 0x01:  # RV32M
                if f3 == 0:
                    regs[rd] = (a * b) & 0xFFFFFFFF
                elif f3 == 4:  # DIV
                    if b == 0:
                        regs[rd] = 0xFFFFFFFF
                    elif a == 0x80000000 and b == 0xFFFFFFFF:
                        regs[rd] = 0x80000000
                    else:
                        sa, sb = s32(a), s32(b)
                        q = int(sa / sb)  # trunc toward zero
                        regs[rd] = q & 0xFFFFFFFF
                elif f3 == 5:  # DIVU
                    regs[rd] = 0xFFFFFFFF if b == 0 else (a // b)
                elif f3 == 6:  # REM
                    if b == 0:
                        regs[rd] = a
                    elif a == 0x80000000 and b == 0xFFFFFFFF:
                        regs[rd] = 0
                    else:
                        sa, sb = s32(a), s32(b)
                        q = int(sa / sb)
                        regs[rd] = (sa - q * sb) & 0xFFFFFFFF
                elif f3 == 7:  # REMU
                    regs[rd] = a if b == 0 else (a % b)
                else:
                    raise RuntimeError(f"unsupported M f3={f3} at 0x{pc:x}")
            else:
                if f3 == 0:
                    regs[rd] = ((a - b) if (f7 & 0x20) else (a + b)) & 0xFFFFFFFF
                elif f3 == 1:
                    regs[rd] = (a << (b & 31)) & 0xFFFFFFFF
                elif f3 == 2:
                    regs[rd] = 1 if s32(a) < s32(b) else 0
                elif f3 == 3:
                    regs[rd] = 1 if a < b else 0
                elif f3 == 4:
                    regs[rd] = a ^ b
                elif f3 == 5:
                    regs[rd] = ((s32(a) >> (b & 31)) & 0xFFFFFFFF) if (f7 & 0x20) else (a >> (b & 31))
                elif f3 == 6:
                    regs[rd] = a | b
                elif f3 == 7:
                    regs[rd] = a & b
        elif op == 0x73:  # SYSTEM
            if f3 == 0 and insn == 0x00000073:  # ECALL
                nr = regs[17]
                a0, a1, a2, a3, a4, a5 = regs[10], regs[11], regs[12], regs[13], regs[14], regs[15]
                if nr == 64:  # write
                    if a0 in (1, 2):
                        for k in range(a2):
                            stdout_buf.append(rd_u8(a1 + k))
                    regs[10] = a2
                elif nr == 56:  # openat
                    regs[10] = next_fd
                    next_fd += 1
                elif nr == 57:  # close
                    regs[10] = 0
                elif nr == 222:  # mmap2
                    regs[10] = GPIO_VA if a5 == 0x10004 else FB_VA
                elif nr == 403:  # clock_gettime64
                    wr_u32(a1 + 0, (cycles // 1_000_000) & 0xFFFFFFFF)
                    wr_u32(a1 + 4, 0)
                    wr_u32(a1 + 8, ((cycles % 1_000_000) * 1000) & 0xFFFFFFFF)
                    wr_u32(a1 + 12, 0)
                    regs[10] = 0
                elif nr == 414:  # ppoll_time64
                    sec = rd_u32(a2)
                    nsec = rd_u32(a2 + 8)
                    sleep_ms_log.append(sec * 1000 + nsec // 1_000_000)
                    regs[10] = 0
                elif nr == 93:  # exit
                    exit_code = s32(a0)
                    break
                else:
                    raise RuntimeError(f"unsupported syscall {nr} at 0x{pc:x}")
            elif f3 == 2 and (insn >> 20) == 0xC00:  # rdcycle
                regs[rd] = cycles & 0xFFFFFFFF
            else:
                raise RuntimeError(f"unsupported system insn 0x{insn:08x} at 0x{pc:x}")
        else:
            raise RuntimeError(f"illegal opcode 0x{op:02x} (0x{insn:08x}) at 0x{pc:x}")

        regs[0] = 0
        pc = next_pc

    assert exit_code is not None, "program did not exit within instruction budget"
    return exit_code, stdout_buf.decode("utf-8", errors="replace"), gpio_log, sleep_ms_log


def get_code_start_off():
    hdr = (ROOT / "nx4cc_rt_blob.h").read_text(encoding="utf-8")
    for line in hdr.splitlines():
        if line.startswith("#define NX4CC_RT_SIZE"):
            rt_sz = int(line.split()[-1].rstrip("uU"))
            return 0x80 + rt_sz
    raise RuntimeError("NX4CC_RT_SIZE not found")


def compile_and_check(td, name, src):
    cpath = td / f"{name}.c"
    epath = td / f"{name}.elf"
    cpath.write_text(src, encoding="utf-8")
    r = subprocess.run([str(NX4CC), "-O2", "-Wall", str(cpath), "-o", str(epath)], capture_output=True, text=True)
    assert r.returncode == 0, f"[{name}] nx4cc failed:\n{r.stdout}\n{r.stderr}"
    elf_bytes = epath.read_bytes()
    # Check only the actual emitted user code slice
    _, _, _, _, p_fsz = struct.unpack_from("<IIIII", elf_bytes, 52)
    code_start = get_code_start_off()
    code_end = p_fsz
    dis_user = subprocess.check_output(
        [
            str(OBJDUMP), "-D", "-b", "binary", "-m", "riscv:rv32",
            f"--start-address={code_start}", f"--stop-address={code_end}", str(epath),
        ],
        text=True,
        stderr=subprocess.DEVNULL,
    )
    assert ".word" not in dis_user and ".2byte" not in dis_user and "illegal" not in dis_user, (
        f"[{name}] illegal RV32 instruction in disassembly:\n{dis_user}"
    )
    return run_rv32im_elf(elf_bytes)


def main():
    assert NX4CC.exists(), f"missing {NX4CC}"
    with tempfile.TemporaryDirectory() as td_s:
        td = Path(td_s)

        # Test 1: Recursion + printf + forward declaration
        rc, out, _, _ = compile_and_check(td, "fib", r"""
#include <stdio.h>
int fib(int n);
int main(void) {
    int f = fib(15);
    printf("fib(%d)=%d hex=0x%04X\n", 15, f, f);
    return f - 610;
}
int fib(int n) {
    if (n <= 1) return n;
    return fib(n - 1) + fib(n - 2);
}
""")
        assert rc == 0 and out == "fib(15)=610 hex=0x0262\n", f"fib mismatch: rc={rc} out={out!r}"
        print("[PASS] Test 1: recursion + forward decl + printf")

        # Test 2: Arithmetic, RV32M mul/div/rem, signed/unsigned, bitwise, ternary, short-circuit, loops
        rc, out, _, _ = compile_and_check(td, "ops", r"""
#define BASE 100
#define MASK 0b1111
int main(void) {
    int a = -37, b = 5;
    int q = a / b;
    int r = a % b;
    unsigned int ua = 0x80000000u;
    unsigned int uq = ua >> 4;
    int s = 0;
    for (int i = 0; i < 10; i++) {
        if (i == 3) continue;
        if (i == 8) break;
        s += i;
    }
    int side = 0;
    int sc1 = (0 && (++side));
    int sc2 = (1 || (++side));
    int ter = (q == -7 && r == -2) ? (BASE + (0xAB & MASK)) : -1;
    printf("q=%d r=%d uq=%08X s=%d ", q, r, uq, s);
    printf("side=%d sc=%d%d ter=%d\n", side, sc1, sc2, ter);
    return (ter == 111 && s == 25 && side == 0 && uq == 0x08000000u) ? 0 : 1;
}
""")
        assert rc == 0, f"ops failed: rc={rc} out={out!r}"
        print(f"[PASS] Test 2: RV32M/ops/short-circuit/loops -> {out.strip()}")

        # Test 3: Global & local unsized arrays, pointers, char/short/int loads, sizeof, do-while
        rc, out, _, _ = compile_and_check(td, "arr_ptr", r"""
static const char banner[] = "NX4";
int g_nums[] = { 10, 20, 30, 40 };

int sum_ptr(int *p, int n) {
    int total = 0;
    int *end = p + n;
    while (p < end) {
        total += *p++;
    }
    return total;
}

int main(void) {
    uint16_t loc[] = { 1, 2, 4, 8, 16 };
    int lsum = 0;
    int i = 0;
    do {
        lsum += loc[i];
        i++;
    } while (i < 5);
    int gsum = sum_ptr(g_nums, 4);
    int sz_g = sizeof(g_nums);
    int sz_l = sizeof(loc);
    int diff = (&g_nums[3]) - (&g_nums[0]);
    signed char negc = (char)0xFE;
    printf("%s g=%d l=%d sz=%d,%d diff=%d negc=%d\n", banner, gsum, lsum, sz_g, sz_l, diff, (int)negc);
    return (gsum == 100 && lsum == 31 && sz_g == 16 && sz_l == 10 && diff == 3 && negc == -2) ? 0 : 1;
}
""")
        assert rc == 0 and "negc=-2" in out, f"arr_ptr failed: rc={rc} out={out!r}"
        print(f"[PASS] Test 3: arrays/pointers/sizeof/casts -> {out.strip()}")

        # Test 4: argc/argv + string/mem builtins + byte pointer cast + fflush/atoi/abs
        rc, out, _, _ = compile_and_check(td, "argv_mem", r"""
int main(int argc, char **argv) {
    char buf[16];
    memset(buf, 0, 16);
    memcpy(buf, argv[0], strlen(argv[0]));
    uint32_t word = 0x11223344u;
    uint8_t *bp = (uint8_t *)&word;
    int v = abs(atoi("-42"));
    printf("argc=%d a0=%s b0=%02X b3=%02X v=%d\n", argc, buf, (unsigned int)bp[0], (unsigned int)bp[3], v);
    fflush(stdout);
    return (argc == 1 && bp[0] == 0x44 && bp[3] == 0x11 && strlen(buf) == 4 && v == 42) ? 0 : 1;
}
""")
        assert rc == 0 and "argc=1 a0=prog b0=44 b3=11 v=42" in out, f"argv_mem failed: rc={rc} out={out!r}"
        print(f"[PASS] Test 4: argc/argv + strlen/memcpy/memset + fflush/atoi/abs -> {out.strip()}")

        # Test 4: Full Nexys 4 DDR LED Marquee + 7-Seg + msleep + rdcycle
        rc, out, gpio_log, sleep_log = compile_and_check(td, "marquee", r"""
#define STEPS 4
#define DELAY_MS 50

int main(void) {
    uint32_t t0 = rdcycle();
    for (int i = 0; i < STEPS; i++) {
        led_write(1 << i);
        seg_write(0x20260000u | (uint32_t)i);
        msleep(DELAY_MS);
    }
    led_auto();
    seg_pc();
    uint32_t dt = rdcycle() - t0;
    printf("marquee done dt=%u\n", dt);
    return 0;
}
""")
        assert rc == 0, f"marquee failed: rc={rc} out={out!r}"
        led_dats = [v & 0xFFFF for off, v in gpio_log if off == 0x04]
        seg_vals = [v for off, v in gpio_log if off == 0x0C]
        assert led_dats == [1, 2, 4, 8], f"unexpected LED sequence: {led_dats}"
        assert seg_vals == [0x20260000, 0x20260001, 0x20260002, 0x20260003], f"unexpected SEG: {seg_vals}"
        assert sleep_log == [50, 50, 50, 50], f"unexpected sleeps: {sleep_log}"
        assert gpio_log[-1] == (0x10, 0), f"seg_pc not restored: {gpio_log[-2:]}"
        print(f"[PASS] Test 4: Nexys4 LED marquee + 7-seg + msleep -> {out.strip()}")

    print("ALL nx4cc HOST & RV32IM EMULATION TESTS PASSED!")


if __name__ == "__main__":
    main()
