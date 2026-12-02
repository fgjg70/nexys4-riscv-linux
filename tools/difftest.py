#!/usr/bin/env python3
"""
tools/difftest.py — Independent RV32IMA + Zicsr + Zicntr + M/S/U + Sv32 Golden ISS
                    and Cycle-Ordered Instruction-Commit Difftest + Fuzzer for rv32_soc.

Runs the real pure-Verilog `rv32_soc` (8 KB VIPT I$/D$ + 256 B L0D + Sv32 MMU +
CLINT/PLIC/UART/SPI) in Vivado xsim via `sim/tb_difftest.v`, captures every retired
instruction and trap event, and compares bit-for-bit against an independent spec-driven
RV32IMA-Sv32 Golden Instruction Set Simulator.

Usage:
    python tools/difftest.py --existing          # Difftest existing SoC hex suites
    python tools/difftest.py --fuzz              # Run randomized RV32IMA+Sv32+IRQ fuzz suite
    python tools/difftest.py --all               # Run both existing + fuzz (default & DIV_RADIX4)
"""
from __future__ import annotations

import argparse
import os
import random
import shutil
import struct
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
import verify  # noqa: E402

RAM_BASE = 0x8000_0000
RAM_SIZE = 256 * 1024
RAM_END = RAM_BASE + RAM_SIZE
TOHOST_ADDR = 0x8003_F000

PRIV_U = 0
PRIV_S = 1
PRIV_M = 3

CAUSE_INSN_MISALIGN = 0
CAUSE_INSN_ACCESS = 1
CAUSE_ILLEGAL = 2
CAUSE_BREAKPOINT = 3
CAUSE_LOAD_MISALIGN = 4
CAUSE_LOAD_ACCESS = 5
CAUSE_STORE_MISALIGN = 6
CAUSE_STORE_ACCESS = 7
CAUSE_ECALL_U = 8
CAUSE_ECALL_S = 9
CAUSE_ECALL_M = 11
CAUSE_INSN_PAGE = 12
CAUSE_LOAD_PAGE = 13
CAUSE_STORE_PAGE = 15

MEDELEG_MASK = 0xB3FF
MIDELEG_MASK = 0x0222

MSTATUS_SIE = 1 << 1
MSTATUS_MIE = 1 << 3
MSTATUS_SPIE = 1 << 5
MSTATUS_MPIE = 1 << 7
MSTATUS_SPP = 1 << 8
MSTATUS_MPP_SHIFT = 11
MSTATUS_MPP_MASK = 3 << 11
MSTATUS_MPRV = 1 << 17
MSTATUS_SUM = 1 << 18
MSTATUS_MXR = 1 << 19
MSTATUS_TVM = 1 << 20
MSTATUS_TW = 1 << 21
MSTATUS_TSR = 1 << 22

MISA_VAL = 0x4014_1101  # RV32IMASU

VALID_CSRS = {
    0x100, 0x104, 0x105, 0x106, 0x10A, 0x140, 0x141, 0x142, 0x143, 0x144, 0x180,
    0x300, 0x301, 0x302, 0x303, 0x304, 0x305, 0x306, 0x30A, 0x310, 0x31A, 0x320,
    0x340, 0x341, 0x342, 0x343, 0x344,
    0xB00, 0xB02, 0xB80, 0xB82,
    0xC00, 0xC01, 0xC02, 0xC80, 0xC81, 0xC82,
    0xF11, 0xF12, 0xF13, 0xF14, 0xF15,
}
VOLATILE_CSRS = {0xB00, 0xB02, 0xB80, 0xB82, 0xC00, 0xC01, 0xC02, 0xC80, 0xC81, 0xC82, 0x344, 0x144}


def s32(v: int) -> int:
    v &= 0xFFFF_FFFF
    return v - 0x1_0000_0000 if (v & 0x8000_0000) else v


def u32(v: int) -> int:
    return v & 0xFFFF_FFFF


def sext(v: int, bits: int) -> int:
    mask = (1 << bits) - 1
    v &= mask
    sign = 1 << (bits - 1)
    return (v ^ sign) - sign


def is_mmio_addr(pa: int) -> bool:
    if 0x0000_1000 <= pa < 0x0000_5000:
        return True
    if 0x0200_0000 <= pa < 0x0201_0000:
        return True
    if 0x0C00_0000 <= pa < 0x0C40_0000:
        return True
    if 0x1000_0000 <= pa < 0x1000_6000:
        return True
    return False


class TrapExc(Exception):
    def __init__(self, cause: int, tval: int = 0):
        self.cause = cause
        self.tval = u32(tval)


class RV32GoldenISS:
    """Spec-driven RV32IMA + Zicsr + Zicntr + M/S/U + Sv32 reference model."""

    def __init__(self, ram_words: list[int], reset_pc: int = RAM_BASE):
        self.mem = bytearray(RAM_SIZE)
        for i, w in enumerate(ram_words):
            if i * 4 < RAM_SIZE:
                struct.pack_into("<I", self.mem, i * 4, u32(w))
        self.pc = u32(reset_pc)
        self.regs = [0] * 32
        self.priv = PRIV_M
        self.mstatus = 0x0000_1800  # MPP = M
        self.medeleg = 0
        self.mideleg = 0
        self.mie = 0
        self.mip_sw = 0  # SSIP / STIP / SEIP software bits
        self.mtvec = 0x8000_0100
        self.mcounteren = 0
        self.mcountinhibit = 0
        self.mscratch = 0
        self.mepc = 0
        self.mcause = 0
        self.mtval = 0
        self.stvec = 0
        self.scounteren = 0
        self.sscratch = 0
        self.sepc = 0
        self.scause = 0
        self.stval = 0
        self.satp = 0
        self.res_valid = False
        self.res_addr = 0
        self.last_was_volatile = False

    def ram_read32(self, pa: int) -> int:
        pa &= 0xFFFF_FFFC
        if RAM_BASE <= pa < RAM_END:
            return struct.unpack_from("<I", self.mem, pa - RAM_BASE)[0]
        raise TrapExc(CAUSE_LOAD_ACCESS, pa)

    def ram_read_byte(self, pa: int) -> tuple[int, bool]:
        if RAM_BASE <= pa < RAM_END:
            return self.mem[pa - RAM_BASE], False
        if is_mmio_addr(pa):
            return 0, True
        raise TrapExc(CAUSE_LOAD_ACCESS, pa)

    def ram_write_byte(self, pa: int, val: int) -> None:
        if RAM_BASE <= pa < RAM_END:
            self.mem[pa - RAM_BASE] = val & 0xFF
            return
        if is_mmio_addr(pa):
            if 0x0000_1000 <= pa < 0x0000_5000:
                raise TrapExc(CAUSE_STORE_ACCESS, pa)
            return
        raise TrapExc(CAUSE_STORE_ACCESS, pa)

    def _check_perm(self, pte: int, priv: int, access: str) -> bool:
        r = (pte >> 1) & 1
        w = (pte >> 2) & 1
        x = (pte >> 3) & 1
        u = (pte >> 4) & 1
        a = (pte >> 6) & 1
        d = (pte >> 7) & 1
        if not a:
            return False
        sum_b = 1 if (self.mstatus & MSTATUS_SUM) else 0
        mxr_b = 1 if (self.mstatus & MSTATUS_MXR) else 0
        if priv == PRIV_U:
            if not u:
                return False
        else:
            if u and (access == "fetch" or not sum_b):
                return False
        if access == "fetch":
            return bool(x)
        if access == "store":
            return bool(w and d)
        return bool(r or (mxr_b and x))

    def translate(self, va: int, access: str) -> int:
        va = u32(va)
        if access == "fetch":
            eff_priv = self.priv
            pf_cause, af_cause = CAUSE_INSN_PAGE, CAUSE_INSN_ACCESS
        else:
            if self.priv == PRIV_M and (self.mstatus & MSTATUS_MPRV):
                eff_priv = (self.mstatus & MSTATUS_MPP_MASK) >> MSTATUS_MPP_SHIFT
            else:
                eff_priv = self.priv
            if access == "store":
                pf_cause, af_cause = CAUSE_STORE_PAGE, CAUSE_STORE_ACCESS
            else:
                pf_cause, af_cause = CAUSE_LOAD_PAGE, CAUSE_LOAD_ACCESS

        if eff_priv == PRIV_M or ((self.satp >> 31) & 1) == 0:
            return va

        satp_ppn = self.satp & 0x3F_FFFF
        if (satp_ppn >> 20) != 0:
            raise TrapExc(af_cause, va)
        a_addr = ((satp_ppn & 0xF_FFFF) << 12) | (((va >> 22) & 0x3FF) << 2)
        if not (RAM_BASE <= a_addr < RAM_END):
            raise TrapExc(af_cause, va)
        pte1 = struct.unpack_from("<I", self.mem, a_addr - RAM_BASE)[0]
        v1, r1, w1, x1 = pte1 & 1, (pte1 >> 1) & 1, (pte1 >> 2) & 1, (pte1 >> 3) & 1
        if not v1 or (not r1 and w1):
            raise TrapExc(pf_cause, va)
        ppn22 = (pte1 >> 10) & 0x3F_FFFF
        if r1 or x1:
            # 4 MB superpage leaf
            if (ppn22 & 0x3FF) != 0:
                raise TrapExc(pf_cause, va)
            if (ppn22 >> 20) != 0:
                raise TrapExc(af_cause, va)
            if not self._check_perm(pte1, eff_priv, access):
                raise TrapExc(pf_cause, va)
            return ((ppn22 & 0xFFC00) << 12) | (va & 0x003F_FFFF)

        # Non-leaf L1 PTE: reserved D/A/U must be 0
        if pte1 & 0xD0:
            raise TrapExc(pf_cause, va)
        if (ppn22 >> 20) != 0:
            raise TrapExc(af_cause, va)
        a0 = ((ppn22 & 0xF_FFFF) << 12) | (((va >> 12) & 0x3FF) << 2)
        if not (RAM_BASE <= a0 < RAM_END):
            raise TrapExc(af_cause, va)
        pte0 = struct.unpack_from("<I", self.mem, a0 - RAM_BASE)[0]
        v0, r0, w0, x0 = pte0 & 1, (pte0 >> 1) & 1, (pte0 >> 2) & 1, (pte0 >> 3) & 1
        if not v0 or (not r0 and w0) or not (r0 or x0):
            raise TrapExc(pf_cause, va)
        ppn0_22 = (pte0 >> 10) & 0x3F_FFFF
        if (ppn0_22 >> 20) != 0:
            raise TrapExc(af_cause, va)
        if not self._check_perm(pte0, eff_priv, access):
            raise TrapExc(pf_cause, va)
        return ((ppn0_22 & 0xF_FFFF) << 12) | (va & 0xFFF)

    def fetch32(self, va: int) -> int:
        pa = self.translate(va, "fetch")
        if RAM_BASE <= pa < RAM_END:
            return struct.unpack_from("<I", self.mem, pa - RAM_BASE)[0]
        raise TrapExc(CAUSE_INSN_ACCESS, va)

    def load_mem(self, va: int, size: int, unsigned: bool) -> tuple[int, bool]:
        va = u32(va)
        off = va & 3
        needs_split = (size == 2 and off == 3) or (size == 4 and off != 0)
        head_va = va & 0xFFFF_FFFC
        pa0 = self.translate(head_va, "load")
        if RAM_BASE <= pa0 < RAM_END:
            w0 = struct.unpack_from("<I", self.mem, pa0 - RAM_BASE)[0]
            mmio0 = False
        elif is_mmio_addr(pa0):
            w0, mmio0 = 0, True
        else:
            raise TrapExc(CAUSE_LOAD_ACCESS, va)

        if needs_split:
            tail_va = u32(head_va + 4)
            try:
                pa1 = self.translate(tail_va, "load")
            except TrapExc as te:
                raise TrapExc(te.cause, tail_va)
            if RAM_BASE <= pa1 < RAM_END:
                w1 = struct.unpack_from("<I", self.mem, pa1 - RAM_BASE)[0]
                mmio1 = False
            elif is_mmio_addr(pa1):
                w1, mmio1 = 0, True
            else:
                raise TrapExc(CAUSE_LOAD_ACCESS, tail_va)
            comb = ((w1 << 32) | w0) >> (off * 8)
            is_mm = mmio0 or mmio1
        else:
            comb = w0 >> (off * 8)
            is_mm = mmio0

        if size == 1:
            val = (comb & 0xFF) if unsigned else u32(sext(comb & 0xFF, 8))
        elif size == 2:
            val = (comb & 0xFFFF) if unsigned else u32(sext(comb & 0xFFFF, 16))
        else:
            val = u32(comb)
        return val, is_mm

    def store_mem(self, va: int, size: int, wdata: int) -> None:
        va = u32(va)
        off = va & 3
        needs_split = (size == 2 and off == 3) or (size == 4 and off != 0)
        head_va = va & 0xFFFF_FFFC
        pa0 = self.translate(head_va, "store")
        if not (RAM_BASE <= pa0 < RAM_END or (is_mmio_addr(pa0) and not (0x0000_1000 <= pa0 < 0x0000_5000))):
            raise TrapExc(CAUSE_STORE_ACCESS, va)
        if self.res_valid and (head_va >> 2) == self.res_addr:
            self.res_valid = False

        shifted = (u32(wdata) << (off * 8))
        mask8 = ((1 << size) - 1) << off
        head_strb = mask8 & 0xF
        tail_strb = (mask8 >> 4) & 0xF

        if RAM_BASE <= pa0 < RAM_END:
            for b in range(4):
                if (head_strb >> b) & 1:
                    self.mem[pa0 - RAM_BASE + b] = (shifted >> (b * 8)) & 0xFF

        if needs_split:
            tail_va = u32(head_va + 4)
            try:
                pa1 = self.translate(tail_va, "store")
            except TrapExc as te:
                raise TrapExc(te.cause, tail_va)
            if not (RAM_BASE <= pa1 < RAM_END or (is_mmio_addr(pa1) and not (0x0000_1000 <= pa1 < 0x0000_5000))):
                raise TrapExc(CAUSE_STORE_ACCESS, tail_va)
            if self.res_valid and (tail_va >> 2) == self.res_addr:
                self.res_valid = False
            if RAM_BASE <= pa1 < RAM_END:
                for b in range(4):
                    if (tail_strb >> b) & 1:
                        self.mem[pa1 - RAM_BASE + b] = (shifted >> ((4 + b) * 8)) & 0xFF

    def csr_check_access(self, addr: int, is_write: bool) -> None:
        if addr not in VALID_CSRS:
            raise TrapExc(CAUSE_ILLEGAL, 0)
        if is_write and ((addr >> 10) & 3) == 3:
            raise TrapExc(CAUSE_ILLEGAL, 0)
        req_priv = (addr >> 8) & 3
        if self.priv < req_priv:
            raise TrapExc(CAUSE_ILLEGAL, 0)
        if self.priv == PRIV_S and (self.mstatus & MSTATUS_TVM) and addr == 0x180:
            raise TrapExc(CAUSE_ILLEGAL, 0)
        if addr in (0xC00, 0xC80, 0xC01, 0xC81, 0xC02, 0xC82):
            bit = 0 if addr in (0xC00, 0xC80) else (1 if addr in (0xC01, 0xC81) else 2)
            m_ok = bool((self.mcounteren >> bit) & 1)
            s_ok = bool((self.scounteren >> bit) & 1)
            if self.priv == PRIV_S and not m_ok:
                raise TrapExc(CAUSE_ILLEGAL, 0)
            if self.priv == PRIV_U and not (m_ok and s_ok):
                raise TrapExc(CAUSE_ILLEGAL, 0)

    def csr_read(self, addr: int) -> int:
        if addr == 0x100:  # sstatus
            return self.mstatus & (MSTATUS_MXR | MSTATUS_SUM | MSTATUS_SPP | MSTATUS_SPIE | MSTATUS_SIE)
        if addr == 0x104:  # sie
            return self.mie & self.mideleg
        if addr == 0x105:  return self.stvec
        if addr == 0x106:  return self.scounteren & 7
        if addr == 0x10A:  return 0
        if addr == 0x140:  return self.sscratch
        if addr == 0x141:  return self.sepc
        if addr == 0x142:  return self.scause
        if addr == 0x143:  return self.stval
        if addr == 0x144:  return self.mip_sw & self.mideleg
        if addr == 0x180:  return self.satp
        if addr == 0x300:  return self.mstatus
        if addr == 0x301:  return MISA_VAL
        if addr == 0x302:  return self.medeleg
        if addr == 0x303:  return self.mideleg
        if addr == 0x304:  return self.mie
        if addr == 0x305:  return self.mtvec
        if addr == 0x306:  return self.mcounteren & 7
        if addr in (0x30A, 0x310, 0x31A): return 0
        if addr == 0x320:  return self.mcountinhibit & 5
        if addr == 0x340:  return self.mscratch
        if addr == 0x341:  return self.mepc
        if addr == 0x342:  return self.mcause
        if addr == 0x343:  return self.mtval
        if addr == 0x344:  return self.mip_sw
        if addr == 0xF13:  return 0x0001_0000
        if addr in (0xF11, 0xF12, 0xF14, 0xF15): return 0
        return 0

    def csr_write(self, addr: int, val: int, cmd: int, src: int) -> None:
        val = u32(val)
        if addr == 0x300:
            keep_mpp = self.mstatus & MSTATUS_MPP_MASK
            new_mpp = val & MSTATUS_MPP_MASK
            if new_mpp == (2 << MSTATUS_MPP_SHIFT):
                new_mpp = keep_mpp
            mask = (MSTATUS_SIE | MSTATUS_MIE | MSTATUS_SPIE | MSTATUS_MPIE | MSTATUS_SPP |
                    MSTATUS_MPRV | MSTATUS_SUM | MSTATUS_MXR | MSTATUS_TVM | MSTATUS_TW | MSTATUS_TSR)
            self.mstatus = (val & mask) | new_mpp
        elif addr == 0x100:
            mask = MSTATUS_SIE | MSTATUS_SPIE | MSTATUS_SPP | MSTATUS_SUM | MSTATUS_MXR
            self.mstatus = (self.mstatus & ~mask) | (val & mask)
        elif addr == 0x302:
            self.medeleg = val & MEDELEG_MASK
        elif addr == 0x303:
            self.mideleg = val & MIDELEG_MASK
        elif addr == 0x304:
            self.mie = val & 0xAAA
        elif addr == 0x104:
            m = self.mideleg & 0x222
            self.mie = (self.mie & ~m) | (val & m)
        elif addr == 0x344:
            # Priv Spec 3.1.9: update mip_sw bit 9 from cmd/src directly
            self.mip_sw = (self.mip_sw & ~0x022) | (val & 0x022)
            sbit = src & 0x200
            if cmd == 1:
                self.mip_sw = (self.mip_sw & ~0x200) | sbit
            elif cmd == 2:
                self.mip_sw |= sbit
            else:
                self.mip_sw &= ~sbit
        elif addr == 0x144:
            if self.mideleg & 2:
                self.mip_sw = (self.mip_sw & ~2) | (val & 2)
        elif addr == 0x305:
            self.mtvec = (val & 0xFFFF_FFFC) | (1 if (val & 3) == 1 else 0)
        elif addr == 0x105:
            self.stvec = (val & 0xFFFF_FFFC) | (1 if (val & 3) == 1 else 0)
        elif addr == 0x306:
            self.mcounteren = val & 7
        elif addr == 0x106:
            self.scounteren = val & 7
        elif addr == 0x320:
            self.mcountinhibit = val & 5
        elif addr == 0x340:
            self.mscratch = val
        elif addr == 0x341:
            self.mepc = val & 0xFFFF_FFFC
        elif addr == 0x342:
            self.mcause = val
        elif addr == 0x343:
            self.mtval = val
        elif addr == 0x140:
            self.sscratch = val
        elif addr == 0x141:
            self.sepc = val & 0xFFFF_FFFC
        elif addr == 0x142:
            self.scause = val
        elif addr == 0x143:
            self.stval = val
        elif addr == 0x180:
            self.satp = (val & 0x803F_FFFF)
            self.res_valid = False

    def take_trap(self, cause: int, is_irq: bool, tval: int, epc: int | None = None) -> tuple[int, int, int, int, int]:
        if epc is None:
            epc = self.pc
        old_priv = self.priv
        c32 = ((1 << 31) if is_irq else 0) | (cause & 0xF)
        deleg_mask = self.mideleg if is_irq else self.medeleg
        deleg = 1 if (old_priv != PRIV_M and ((deleg_mask >> (cause & 0xF)) & 1)) else 0
        self.res_valid = False
        if deleg:
            self.sepc = epc
            self.scause = c32
            self.stval = u32(tval)
            sie = 1 if (self.mstatus & MSTATUS_SIE) else 0
            self.mstatus &= ~(MSTATUS_SIE | MSTATUS_SPIE | MSTATUS_SPP)
            if sie:
                self.mstatus |= MSTATUS_SPIE
            if old_priv & 1:
                self.mstatus |= MSTATUS_SPP
            self.priv = PRIV_S
            base = self.stvec & 0xFFFF_FFFC
            self.pc = u32(base + ((cause & 0xF) << 2)) if (is_irq and (self.stvec & 3) == 1) else base
        else:
            self.mepc = epc
            self.mcause = c32
            self.mtval = u32(tval)
            mie = 1 if (self.mstatus & MSTATUS_MIE) else 0
            self.mstatus &= ~(MSTATUS_MIE | MSTATUS_MPIE | MSTATUS_MPP_MASK)
            if mie:
                self.mstatus |= MSTATUS_MPIE
            self.mstatus |= (old_priv << MSTATUS_MPP_SHIFT)
            self.priv = PRIV_M
            base = self.mtvec & 0xFFFF_FFFC
            self.pc = u32(base + ((cause & 0xF) << 2)) if (is_irq and (self.mtvec & 3) == 1) else base
        return c32, epc, u32(tval), deleg, old_priv

    def step(self) -> tuple[str, tuple]:
        """Execute one instruction. Returns ('C', (pc, rd, wd, priv, volatile)) or ('T', (c32, epc, tval, deleg, old_priv))."""
        pc0 = self.pc
        priv0 = self.priv
        self.last_was_volatile = False
        try:
            instr = self.fetch32(pc0)
        except TrapExc as te:
            return "T", self.take_trap(te.cause, False, te.tval, pc0)

        opc = instr & 0x7F
        rd = (instr >> 7) & 0x1F
        f3 = (instr >> 12) & 0x7
        rs1 = (instr >> 15) & 0x1F
        rs2 = (instr >> 20) & 0x1F
        f7 = (instr >> 25) & 0x7F
        v1 = self.regs[rs1]
        v2 = self.regs[rs2]
        next_pc = u32(pc0 + 4)
        wr_rd = 0
        wr_val = 0

        try:
            if opc == 0x37:  # LUI
                wr_rd, wr_val = rd, instr & 0xFFFF_F000
            elif opc == 0x17:  # AUIPC
                wr_rd, wr_val = rd, u32(pc0 + (instr & 0xFFFF_F000))
            elif opc == 0x6F:  # JAL
                imm = (((instr >> 31) & 1) << 20) | (((instr >> 12) & 0xFF) << 12) | \
                      (((instr >> 20) & 1) << 11) | (((instr >> 21) & 0x3FF) << 1)
                tgt = u32(pc0 + sext(imm, 21))
                if tgt & 2:
                    raise TrapExc(CAUSE_INSN_MISALIGN, tgt)
                wr_rd, wr_val = rd, next_pc
                next_pc = tgt
            elif opc == 0x67:  # JALR
                if f3 != 0:
                    raise TrapExc(CAUSE_ILLEGAL, instr)
                tgt = u32(v1 + sext(instr >> 20, 12)) & 0xFFFF_FFFE
                if tgt & 2:
                    raise TrapExc(CAUSE_INSN_MISALIGN, tgt)
                wr_rd, wr_val = rd, next_pc
                next_pc = tgt
            elif opc == 0x63:  # BRANCH
                imm = (((instr >> 31) & 1) << 12) | (((instr >> 7) & 1) << 11) | \
                      (((instr >> 25) & 0x3F) << 5) | (((instr >> 8) & 0xF) << 1)
                if f3 == 0:   taken = (v1 == v2)
                elif f3 == 1: taken = (v1 != v2)
                elif f3 == 4: taken = (s32(v1) < s32(v2))
                elif f3 == 5: taken = (s32(v1) >= s32(v2))
                elif f3 == 6: taken = (v1 < v2)
                elif f3 == 7: taken = (v1 >= v2)
                else: raise TrapExc(CAUSE_ILLEGAL, instr)
                if taken:
                    tgt = u32(pc0 + sext(imm, 13))
                    if tgt & 2:
                        raise TrapExc(CAUSE_INSN_MISALIGN, tgt)
                    next_pc = tgt
            elif opc == 0x03:  # LOAD
                addr = u32(v1 + sext(instr >> 20, 12))
                if f3 == 0:   val, mm = self.load_mem(addr, 1, False)
                elif f3 == 1: val, mm = self.load_mem(addr, 2, False)
                elif f3 == 2: val, mm = self.load_mem(addr, 4, False)
                elif f3 == 4: val, mm = self.load_mem(addr, 1, True)
                elif f3 == 5: val, mm = self.load_mem(addr, 2, True)
                else: raise TrapExc(CAUSE_ILLEGAL, instr)
                wr_rd, wr_val = rd, val
                if mm:
                    self.last_was_volatile = True
            elif opc == 0x23:  # STORE
                imm = ((instr >> 25) << 5) | ((instr >> 7) & 0x1F)
                addr = u32(v1 + sext(imm, 12))
                if f3 == 0:   self.store_mem(addr, 1, v2)
                elif f3 == 1: self.store_mem(addr, 2, v2)
                elif f3 == 2: self.store_mem(addr, 4, v2)
                else: raise TrapExc(CAUSE_ILLEGAL, instr)
            elif opc == 0x13:  # OP-IMM
                imm = sext(instr >> 20, 12)
                sh = rs2
                if f3 == 0:   res = u32(v1 + imm)
                elif f3 == 2: res = 1 if s32(v1) < imm else 0
                elif f3 == 3: res = 1 if v1 < u32(imm) else 0
                elif f3 == 4: res = u32(v1 ^ u32(imm))
                elif f3 == 6: res = u32(v1 | u32(imm))
                elif f3 == 7: res = u32(v1 & u32(imm))
                elif f3 == 1:
                    if f7 != 0: raise TrapExc(CAUSE_ILLEGAL, instr)
                    res = u32(v1 << sh)
                elif f3 == 5:
                    if f7 == 0:      res = u32(v1 >> sh)
                    elif f7 == 0x20: res = u32(s32(v1) >> sh)
                    else:            raise TrapExc(CAUSE_ILLEGAL, instr)
                else:
                    raise TrapExc(CAUSE_ILLEGAL, instr)
                wr_rd, wr_val = rd, res
            elif opc == 0x33:  # OP / MULDIV
                if f7 == 0x00:
                    if f3 == 0:   res = u32(v1 + v2)
                    elif f3 == 1: res = u32(v1 << (v2 & 31))
                    elif f3 == 2: res = 1 if s32(v1) < s32(v2) else 0
                    elif f3 == 3: res = 1 if v1 < v2 else 0
                    elif f3 == 4: res = u32(v1 ^ v2)
                    elif f3 == 5: res = u32(v1 >> (v2 & 31))
                    elif f3 == 6: res = u32(v1 | v2)
                    elif f3 == 7: res = u32(v1 & v2)
                elif f7 == 0x20:
                    if f3 == 0:   res = u32(v1 - v2)
                    elif f3 == 5: res = u32(s32(v1) >> (v2 & 31))
                    else: raise TrapExc(CAUSE_ILLEGAL, instr)
                elif f7 == 0x01:  # RV32M
                    if f3 == 0:   res = u32(s32(v1) * s32(v2))
                    elif f3 == 1: res = u32((s32(v1) * s32(v2)) >> 32)
                    elif f3 == 2: res = u32((s32(v1) * v2) >> 32)
                    elif f3 == 3: res = u32((v1 * v2) >> 32)
                    elif f3 == 4:  # DIV
                        if v2 == 0:
                            res = 0xFFFF_FFFF
                        elif v1 == 0x8000_0000 and v2 == 0xFFFF_FFFF:
                            res = 0x8000_0000
                        else:
                            a, b = s32(v1), s32(v2)
                            q = abs(a) // abs(b)
                            res = u32(-q if (a < 0) ^ (b < 0) else q)
                    elif f3 == 5:  # DIVU
                        res = 0xFFFF_FFFF if v2 == 0 else u32(v1 // v2)
                    elif f3 == 6:  # REM
                        if v2 == 0:
                            res = v1
                        elif v1 == 0x8000_0000 and v2 == 0xFFFF_FFFF:
                            res = 0
                        else:
                            a, b = s32(v1), s32(v2)
                            r = abs(a) % abs(b)
                            res = u32(-r if a < 0 else r)
                    elif f3 == 7:  # REMU
                        res = v1 if v2 == 0 else u32(v1 % v2)
                else:
                    raise TrapExc(CAUSE_ILLEGAL, instr)
                wr_rd, wr_val = rd, res
            elif opc == 0x0F:  # MISC-MEM (FENCE / FENCE.I)
                if f3 not in (0, 1):
                    raise TrapExc(CAUSE_ILLEGAL, instr)
            elif opc == 0x2F:  # RV32A AMO
                f5 = f7 >> 2
                if f3 != 2 or f5 not in (0x00, 0x01, 0x02, 0x03, 0x04, 0x08, 0x0C, 0x10, 0x14, 0x18, 0x1C):
                    raise TrapExc(CAUSE_ILLEGAL, instr)
                if f5 == 0x02 and rs2 != 0:
                    raise TrapExc(CAUSE_ILLEGAL, instr)
                addr = v1
                if addr & 3:
                    raise TrapExc(CAUSE_LOAD_MISALIGN if f5 == 0x02 else CAUSE_STORE_MISALIGN, addr)
                if f5 == 0x02:  # LR.W
                    val, mm = self.load_mem(addr, 4, False)
                    self.res_valid = True
                    self.res_addr = addr >> 2
                    wr_rd, wr_val = rd, val
                    if mm:
                        self.last_was_volatile = True
                elif f5 == 0x03:  # SC.W
                    ok = self.res_valid and (self.res_addr == (addr >> 2))
                    self.res_valid = False
                    if ok:
                        self.store_mem(addr, 4, v2)
                        wr_rd, wr_val = rd, 0
                    else:
                        wr_rd, wr_val = rd, 1
                else:
                    # AMO*.W requires store (W+D) permission even on read phase
                    pa = self.translate(addr, "store")
                    if not (RAM_BASE <= pa < RAM_END):
                        raise TrapExc(CAUSE_STORE_ACCESS, addr)
                    old = struct.unpack_from("<I", self.mem, pa - RAM_BASE)[0]
                    if f5 == 0x01:   nw = v2
                    elif f5 == 0x00: nw = u32(old + v2)
                    elif f5 == 0x04: nw = u32(old ^ v2)
                    elif f5 == 0x0C: nw = u32(old & v2)
                    elif f5 == 0x08: nw = u32(old | v2)
                    elif f5 == 0x10: nw = old if s32(old) < s32(v2) else v2
                    elif f5 == 0x14: nw = old if s32(old) > s32(v2) else v2
                    elif f5 == 0x18: nw = old if old < v2 else v2
                    else:            nw = old if old > v2 else v2
                    if self.res_valid and (addr >> 2) == self.res_addr:
                        self.res_valid = False
                    struct.pack_into("<I", self.mem, pa - RAM_BASE, nw)
                    wr_rd, wr_val = rd, old
            elif opc == 0x73:  # SYSTEM
                if f3 == 0:
                    if instr == 0x0000_0073:  # ECALL
                        c = CAUSE_ECALL_M if self.priv == PRIV_M else (CAUSE_ECALL_S if self.priv == PRIV_S else CAUSE_ECALL_U)
                        raise TrapExc(c, 0)
                    elif instr == 0x0010_0073:  # EBREAK
                        raise TrapExc(CAUSE_BREAKPOINT, 0)
                    elif instr == 0x3020_0073:  # MRET
                        if self.priv != PRIV_M:
                            raise TrapExc(CAUSE_ILLEGAL, instr)
                        mpp = (self.mstatus & MSTATUS_MPP_MASK) >> MSTATUS_MPP_SHIFT
                        mpie = 1 if (self.mstatus & MSTATUS_MPIE) else 0
                        self.mstatus &= ~(MSTATUS_MIE | MSTATUS_MPP_MASK)
                        if mpie:
                            self.mstatus |= MSTATUS_MIE
                        self.mstatus |= MSTATUS_MPIE
                        if mpp != PRIV_M:
                            self.mstatus &= ~MSTATUS_MPRV
                        self.priv = mpp
                        self.res_valid = False
                        next_pc = self.mepc
                    elif instr == 0x1020_0073:  # SRET
                        if self.priv == PRIV_U or (self.priv == PRIV_S and (self.mstatus & MSTATUS_TSR)):
                            raise TrapExc(CAUSE_ILLEGAL, instr)
                        spp = 1 if (self.mstatus & MSTATUS_SPP) else 0
                        spie = 1 if (self.mstatus & MSTATUS_SPIE) else 0
                        self.mstatus &= ~(MSTATUS_SIE | MSTATUS_SPP | MSTATUS_MPRV)
                        if spie:
                            self.mstatus |= MSTATUS_SIE
                        self.mstatus |= MSTATUS_SPIE
                        self.priv = spp
                        self.res_valid = False
                        next_pc = self.sepc
                    elif instr == 0x1050_0073:  # WFI
                        if self.priv == PRIV_U or (self.priv == PRIV_S and (self.mstatus & MSTATUS_TW)):
                            raise TrapExc(CAUSE_ILLEGAL, instr)
                    elif f7 == 0x09 and rd == 0:  # SFENCE.VMA
                        if self.priv == PRIV_U or (self.priv == PRIV_S and (self.mstatus & MSTATUS_TVM)):
                            raise TrapExc(CAUSE_ILLEGAL, instr)
                        self.res_valid = False
                    else:
                        raise TrapExc(CAUSE_ILLEGAL, instr)
                elif f3 in (1, 2, 3, 5, 6, 7):
                    csr_addr = (instr >> 20) & 0xFFF
                    cmd = f3 & 3
                    src = rs1 if (f3 & 4) else v1
                    is_wr = (cmd == 1) or (rs1 != 0)
                    try:
                        self.csr_check_access(csr_addr, is_wr)
                    except TrapExc:
                        raise TrapExc(CAUSE_ILLEGAL, instr)
                    old = self.csr_read(csr_addr)
                    if is_wr:
                        nw = src if cmd == 1 else ((old | src) if cmd == 2 else (old & ~src))
                        self.csr_write(csr_addr, nw, cmd, src)
                    wr_rd, wr_val = rd, old
                    if csr_addr in VOLATILE_CSRS:
                        self.last_was_volatile = True
                else:
                    raise TrapExc(CAUSE_ILLEGAL, instr)
            else:
                raise TrapExc(CAUSE_ILLEGAL, instr)
        except TrapExc as te:
            return "T", self.take_trap(te.cause, False, te.tval, pc0)

        if wr_rd != 0:
            self.regs[wr_rd] = u32(wr_val)
        else:
            wr_val = 0
        self.pc = next_pc
        return "C", (pc0, wr_rd, u32(wr_val), priv0, self.last_was_volatile)


# ============================================================================
# Difftest Runner (Compiles tb_difftest once per mode, diffs RTL trace vs ISS)
# ============================================================================

def compile_difftest(vivado_bin: Path, work_dir: Path, defines: list[str]) -> str:
    xvlog = str(vivado_bin / ("xvlog.bat" if os.name == "nt" else "xvlog"))
    xelab = str(vivado_bin / ("xelab.bat" if os.name == "nt" else "xelab"))
    snap = "snap_difftest_" + ("r4" if "DIV_RADIX4" in defines else "r2")
    files = [str(ROOT / f) for f in (verify.LINUX_SOC_RTL + ["sim/tb_difftest.v"])]
    cmd_v = [xvlog, "--nolog", "-i", str(verify.INCDIR)]
    for d in defines:
        cmd_v += ["-d", d]
    cmd_v += files
    r = verify.run_cmd(cmd_v, work_dir)
    if r.returncode != 0:
        raise RuntimeError(f"xvlog failed:\n{r.stdout[-2500:]}")
    r = verify.run_cmd([xelab, "--nolog", "-mt", "off", "-debug", "off", "tb_difftest", "-s", snap], work_dir)
    if r.returncode != 0:
        raise RuntimeError(f"xelab failed:\n{r.stdout[-2500:]}")
    return snap


def load_hex_words(hex_path: Path) -> list[int]:
    words = []
    for line in hex_path.read_text(encoding="utf-8").splitlines():
        s = line.strip()
        if s and not s.startswith("//"):
            words.append(int(s, 16))
    return words


def run_and_diff(
    vivado_bin: Path,
    work_dir: Path,
    snap: str,
    hex_path: Path,
    name: str,
    ram_lat: int = 4,
    max_cycles: int = 600000,
    expect_tohost: int | None = 1,
) -> tuple[bool, str]:
    xsim = str(vivado_bin / ("xsim.bat" if os.name == "nt" else "xsim"))
    trace_path = work_dir / f"{name}_lat{ram_lat}.trace"
    t0 = time.time()
    cmd = [
        xsim, snap, "--nolog", "-R",
        "-testplusarg", f"ram={hex_path.as_posix()}",
        "-testplusarg", f"trace={trace_path.as_posix()}",
        "-testplusarg", f"ram_lat={ram_lat}",
        "-testplusarg", f"max_cycles={max_cycles}",
    ]
    r = verify.run_cmd(cmd, work_dir)
    if r.returncode != 0 or "RESULT : DONE" not in r.stdout or "ERROR:" in r.stdout:
        return False, f"xsim error/timeout ({time.time()-t0:.1f}s):\n{r.stdout[-1500:]}", 0, 0

    if expect_tohost is not None:
        marker = f"tohost=0x{expect_tohost:08x}"
        if marker not in r.stdout:
            return False, f"unexpected tohost (wanted {marker}):\n{r.stdout[-800:]}", 0, 0

    words = load_hex_words(hex_path)
    iss = RV32GoldenISS(words, reset_pc=RAM_BASE)
    retired = 0
    traps = 0
    vol_syncs = 0

    with trace_path.open("r", encoding="utf-8") as tf:
        for lineno, raw in enumerate(tf, 1):
            parts = raw.strip().split()
            if not parts:
                continue
            kind = parts[0]
            if kind == "T":
                rtl_c32 = int(parts[1], 16)
                rtl_epc = int(parts[2], 16)
                rtl_tval = int(parts[3], 16)
                rtl_del = int(parts[4])
                rtl_oprv = int(parts[5])
                is_irq = bool(rtl_c32 >> 31)
                if is_irq:
                    # Asynchronous interrupt: verify architectural legality & exact EPC
                    if rtl_epc != iss.pc:
                        return False, (f"IRQ EPC mismatch at line {lineno} (retired={retired}): "
                                       f"RTL epc=0x{rtl_epc:08x} vs ISS pc=0x{iss.pc:08x} cause=0x{rtl_c32:08x}"), retired, traps
                    if rtl_oprv != iss.priv:
                        return False, (f"IRQ priv mismatch at line {lineno}: RTL={rtl_oprv} vs ISS={iss.priv}"), retired, traps
                    exp_c32, exp_epc, exp_tval, exp_del, exp_oprv = iss.take_trap(rtl_c32 & 0xF, True, 0, iss.pc)
                    if (rtl_c32, rtl_epc, rtl_tval, rtl_del, rtl_oprv) != (exp_c32, exp_epc, exp_tval, exp_del, exp_oprv):
                        return False, (f"IRQ state mismatch at line {lineno}: "
                                       f"RTL=({rtl_c32:08x},{rtl_epc:08x},{rtl_tval:08x},del={rtl_del},p={rtl_oprv}) vs "
                                       f"ISS=({exp_c32:08x},{exp_epc:08x},{exp_tval:08x},del={exp_del},p={exp_oprv})"), retired, traps
                    traps += 1
                    continue

                ek, ev = iss.step()
                if ek != "T":
                    return False, (f"Unexpected RTL trap at line {lineno} (retired={retired}): "
                                   f"RTL T(c=0x{rtl_c32:08x}, epc=0x{rtl_epc:08x}, tval=0x{rtl_tval:08x}, p={rtl_oprv}) "
                                   f"vs ISS C(pc=0x{ev[0]:08x}, rd={ev[1]}, wd=0x{ev[2]:08x}, p={ev[3]})"), retired, traps
                if ev != (rtl_c32, rtl_epc, rtl_tval, rtl_del, rtl_oprv):
                    return False, (f"Trap mismatch at line {lineno} (retired={retired}):\n"
                                   f"  RTL: cause=0x{rtl_c32:08x} epc=0x{rtl_epc:08x} tval=0x{rtl_tval:08x} del={rtl_del} priv={rtl_oprv}\n"
                                   f"  ISS: cause=0x{ev[0]:08x} epc=0x{ev[1]:08x} tval=0x{ev[2]:08x} del={ev[3]} priv={ev[4]}"), retired, traps
                traps += 1
            elif kind == "C":
                rtl_pc = int(parts[1], 16)
                rtl_rd = int(parts[2])
                rtl_wd = int(parts[3], 16)
                rtl_prv = int(parts[4])
                ek, ev = iss.step()
                if ek != "C":
                    return False, (f"Missed trap at line {lineno} (retired={retired}): "
                                   f"RTL C(pc=0x{rtl_pc:08x}, rd={rtl_rd}, wd=0x{rtl_wd:08x}, p={rtl_prv}) "
                                   f"vs ISS T(c=0x{ev[0]:08x}, epc=0x{ev[1]:08x}, tval=0x{ev[2]:08x}, p={ev[4]})"), retired, traps
                exp_pc, exp_rd, exp_wd, exp_prv, was_vol = ev
                if rtl_pc != exp_pc or rtl_rd != exp_rd or rtl_prv != exp_prv:
                    return False, (f"Commit mismatch at line {lineno} (retired={retired}):\n"
                                   f"  RTL: pc=0x{rtl_pc:08x} rd=x{rtl_rd:<2d} wd=0x{rtl_wd:08x} priv={rtl_prv}\n"
                                   f"  ISS: pc=0x{exp_pc:08x} rd=x{exp_rd:<2d} wd=0x{exp_wd:08x} priv={exp_prv}"), retired, traps
                if was_vol:
                    if rtl_rd != 0:
                        iss.regs[rtl_rd] = rtl_wd
                    vol_syncs += 1
                elif rtl_wd != exp_wd:
                    return False, (f"Writeback mismatch at line {lineno} (retired={retired}):\n"
                                   f"  RTL: pc=0x{rtl_pc:08x} rd=x{rtl_rd:<2d} wd=0x{rtl_wd:08x} priv={rtl_prv}\n"
                                   f"  ISS: pc=0x{exp_pc:08x} rd=x{exp_rd:<2d} wd=0x{exp_wd:08x} priv={exp_prv}"), retired, traps
                retired += 1

    dt = time.time() - t0
    return True, f"retired={retired:,}, traps={traps}, vol_syncs={vol_syncs}, lat={ram_lat}, {dt:.1f}s", retired, traps


# ============================================================================
# Randomized RV32IMA + Sv32 + Cache-Thrash + Trap/IRQ Stress Fuzzer
# ============================================================================

def _enc_r(f7, rs2, rs1, f3, rd, opc=0x33):
    return ((f7 & 0x7F) << 25) | ((rs2 & 31) << 20) | ((rs1 & 31) << 15) | ((f3 & 7) << 12) | ((rd & 31) << 7) | (opc & 0x7F)


def _enc_i(imm, rs1, f3, rd, opc):
    return ((imm & 0xFFF) << 20) | ((rs1 & 31) << 15) | ((f3 & 7) << 12) | ((rd & 31) << 7) | (opc & 0x7F)


def _enc_s(imm, rs2, rs1, f3, opc=0x23):
    return (((imm >> 5) & 0x7F) << 25) | ((rs2 & 31) << 20) | ((rs1 & 31) << 15) | ((f3 & 7) << 12) | ((imm & 31) << 7) | (opc & 0x7F)


def _enc_b(imm, rs2, rs1, f3):
    return (((imm >> 12) & 1) << 31) | (((imm >> 5) & 0x3F) << 25) | ((rs2 & 31) << 20) | \
           ((rs1 & 31) << 15) | ((f3 & 7) << 12) | (((imm >> 1) & 0xF) << 8) | (((imm >> 11) & 1) << 7) | 0x63


def _enc_u(imm20, rd, opc):
    return ((imm20 & 0xFFFFF) << 12) | ((rd & 31) << 7) | (opc & 0x7F)


def _enc_j(imm, rd):
    return (((imm >> 20) & 1) << 31) | (((imm >> 1) & 0x3FF) << 21) | (((imm >> 11) & 1) << 20) | \
           (((imm >> 12) & 0xFF) << 12) | ((rd & 31) << 7) | 0x6F


def _li(rd: int, val: int) -> list[int]:
    val = u32(val)
    lo = val & 0xFFF
    hi = (val >> 12) & 0xFFFFF
    if lo >= 0x800:
        hi = (hi + 1) & 0xFFFFF
        lo -= 0x1000
    return [_enc_u(hi, rd, 0x37), _enc_i(lo, rd, 0, rd, 0x13)]


def generate_fuzz_hex(
    out_hex: Path,
    seed: int,
    mode: str = "bare",
    n_blocks: int = 220,
    enable_timer_irq: bool = False,
) -> None:
    """
    Generate a rich randomized RV32IMA + Zicsr + Sv32 + Trap + IRQ stress program.
    Memory map (within 256 KB RAM 0x8000_0000 .. 0x8003_FFFF):
      0x8000_0000 .. 0x8000_03FF : Startup + Sv32 page-table builder + trap handlers
      0x8000_0400 .. 0x8000_FFFF : Randomized instruction stream + small callees (hits I$ & BTB!)
      0x8001_0000 .. 0x8002_FFFF : 128 KB data arena (32 × 4 KB pages -> thrashes 8-entry DTLB & 2-way L1D!)
      0x8003_0000 .. 0x8003_1FFF : L1 & L0 Sv32 page tables
      0x8003_F000                : tohost
    Registers:
      x1 (ra): link / scratch
      x2 (sp): base pointer rotating across 32 data pages (0x8001_0000 .. 0x8002_F000)
      x3 (gp): secondary base pointer (for 2-way L1D conflict thrashing!)
      x4 (tp): callee table base / scratch
      x5..x27: randomized GPR working set
      x28 (t3): loop counter
      x29 (t4): bad/faulting address (0x7000_0000 or U=0/RO page)
      x30 (t5): trap scratch
      x31 (t6): tohost address (0x8003_F000)
    """
    rng = random.Random(seed)
    mem = [0x0000_0013] * (0x10000 // 4)  # 64 KB code region filled with NOP

    def put_at(addr: int, insns: list[int]) -> int:
        idx = (addr - RAM_BASE) // 4
        for w in insns:
            mem[idx] = u32(w)
            idx += 1
        return addr + 4 * len(insns)

    # ---- Trap handler @ 0x8000_0200 (M-mode) and 0x8000_0280 (S-mode) ----
    # Handles BOTH synchronous faults (advance epc+4, or epc+0 if IRQ) AND timer IRQ (bump mtimecmp)!
    # Also deliberately executes a MUL/DIV inside trap handler to catch Bug #4!
    m_handler_pc = 0x8000_0400
    s_handler_pc = 0x8000_0480
    body_start_pc = 0x8000_1000

    mh: list[int] = []
    mh += [_enc_i(0x340, 30, 1, 30, 0x73)]                # csrrw x30, mscratch, x30 (preserve x30 across nested IRQ!)
    # Quick DIV inside trap handler (stresses Bug #4 cancel!)
    mh += [_enc_i(1000, 0, 0, 30, 0x13)]                  # addi x30, x0, 1000
    mh += [_enc_r(0x01, 28, 30, 4, 30)]                   # div  x30, x30, x28
    mh += [_enc_i(0x342, 0, 2, 30, 0x73)]                 # csrr x30, mcause
    # Check MSB (IRQ): blt x30, x0, irq_branch
    irq_b_idx = len(mh)
    mh += [0]  # placeholder blt x30, x0, +off
    # Sync exception: skip+4
    mh += [_enc_i(0x341, 0, 2, 30, 0x73)]                 # csrr x30, mepc
    mh += [_enc_i(4, 30, 0, 30, 0x13)]                    # addi x30, x30, 4
    mh += [_enc_i(0x341, 30, 1, 0, 0x73)]                 # csrw mepc, x30
    mh += [_enc_i(0x340, 30, 1, 30, 0x73)]                # restore x30 from mscratch
    mh += [0x3020_0073]                                   # mret
    # IRQ branch: bump CLINT mtimecmp += 260 (at 0x0200_4000 / 0x0200_BFF8)
    irq_off = (len(mh) - irq_b_idx) * 4
    mh[irq_b_idx] = _enc_b(irq_off, 0, 30, 4)             # blt x30, x0, irq_off
    mh += _li(30, 0x0200_BFF8)                            # &mtime_lo
    mh += [_enc_i(0, 30, 2, 30, 0x03)]                    # lw x30, 0(x30)
    mh += [_enc_i(260, 30, 0, 30, 0x13)]                  # addi x30, x30, 260
    mh += _li(29, 0x0200_4000)                            # &mtimecmp_lo
    mh += [_enc_s(0, 30, 29, 2)]                          # sw x30, 0(x29)
    mh += _li(29, 0x8002_F000 if mode in ("sv32_s", "sv32_u", "linux_kern") else 0x7000_0000)  # restore x29 = faulting addr
    mh += [_enc_i(0x340, 30, 1, 30, 0x73)]                # restore x30 from mscratch
    mh += [0x3020_0073]                                   # mret
    assert len(mh) * 4 <= 0x80, f"m_handler too big: {len(mh)*4}"
    put_at(m_handler_pc, mh)

    # S-mode handler @ 0x8000_0280 (handles delegated faults in S/U mode)
    sh: list[int] = []
    sh += [_enc_i(0x141, 0, 2, 30, 0x73)]                 # csrr x30, sepc
    sh += [_enc_i(4, 30, 0, 30, 0x13)]                    # addi x30, x30, 4
    sh += [_enc_i(0x141, 30, 1, 0, 0x73)]                 # csrw sepc, x30
    sh += [0x1020_0073]                                   # sret
    put_at(s_handler_pc, sh)

    # ---- Startup @ 0x8000_0000 ----
    st: list[int] = []
    st += _li(30, m_handler_pc)
    st += [_enc_i(0x305, 30, 1, 0, 0x73)]                 # csrw mtvec, m_handler_pc
    st += _li(30, s_handler_pc)
    st += [_enc_i(0x105, 30, 1, 0, 0x73)]                 # csrw stvec, s_handler_pc
    if mode in ("sv32_s", "sv32_u", "linux_kern"):
        # Delegate ILLEGAL(2), INSN_MISALIGN(0), LOAD_MIS(4), STORE_MIS(6), LOAD_PF(13), STORE_PF(15), ECALL_U(8) to S-mode
        deleg_e = (1 << 0) | (1 << 2) | (1 << 4) | (1 << 6) | (1 << 8) | (1 << 13) | (1 << 15)
        st += _li(30, deleg_e)
        st += [_enc_i(0x302, 30, 1, 0, 0x73)]             # csrw medeleg, x30
        st += [_enc_i(0x303, 0, 1, 0, 0x73)]              # csrw mideleg, 0
        # Build Sv32 L1 PT #A @ 0x8003_0000, L0 PT #A @ 0x8003_1000
        # Also build alternate L1 PT #B @ 0x8003_2000 (for dynamic satp context switching in linux_kern!)
        st += _li(30, 0x8003_0800)
        st += _li(29, (0x80031 << 10) | 0x01)
        st += [_enc_s(0, 29, 30, 2)]
        st += _li(30, 0x8003_2800)
        st += [_enc_s(0, 29, 30, 2)]
        # Map 64 × 4 KB pages (0x8000_0000 .. 0x8003_FFFF) identity:
        #   sv32_s / linux_kern: U=0 (0xCF) so S-mode can fetch & r/w;
        #   sv32_u: U=1 (0xDF) for user pages, except Page 0 (0x8000_0000, S-mode s_handler) MUST be U=0 (0xCF)!
        page_flags = 0xDF if mode == "sv32_u" else 0xCF
        st += _li(5, 0x8003_1000)
        st += _li(6, 0x80000)
        st += _li(7, 64)
        lp = len(st)
        st += [_enc_i(10, 6, 1, 8, 0x13)]                 # slli x8, x6, 10
        st += [_enc_i(page_flags, 8, 6, 8, 0x13)]         # ori  x8, x8, page_flags
        st += [_enc_s(0, 8, 5, 2)]                        # sw   x8, 0(x5)
        st += [_enc_i(4, 5, 0, 5, 0x13)]                  # addi x5, x5, 4
        st += [_enc_i(1, 6, 0, 6, 0x13)]                  # addi x6, x6, 1
        st += [_enc_i(-1, 7, 0, 7, 0x13)]                 # addi x7, x7, -1
        st += [_enc_b((lp - len(st)) * 4, 0, 7, 1)]       # bne  x7, x0, lp
        # Page 0 (0x8000_0000, holding s_handler @ 0x8000_0280) always U=0 (0xCF) for S-mode execution!
        st += _li(5, 0x8003_1000)
        st += _li(6, (0x80000 << 10) | 0xCF)
        st += [_enc_s(0, 6, 5, 2)]
        # Fault target page 0x8002_F000 (L0[0x2F]):
        #   sv32_s / linux_kern: U=1 (0x53, SUM=0 -> Load & Store PF!); sv32_u: U=0 (0xCF -> Load & Store PF!)
        fault_flags = 0xCF if mode == "sv32_u" else 0x53
        st += _li(5, 0x8003_1000 + 0x2F * 4)
        st += _li(6, (0x8002F << 10) | fault_flags)
        st += [_enc_s(0, 6, 5, 2)]
        # Also map 4 MB superpage VA 0xC000_0000 (L1[0x300]) -> PA 0x8000_0000 in BOTH L1 #A and L1 #B
        st += _li(5, 0x8003_0000 + 0x300 * 4)
        st += _li(6, (0x80000 << 10) | page_flags)
        st += [_enc_s(0, 6, 5, 2)]
        st += _li(5, 0x8003_2000 + 0x300 * 4)
        st += [_enc_s(0, 6, 5, 2)]
        # Enable satp = 0x8008_0030 & sfence.vma
        st += _li(30, 0x8008_0030)
        st += [_enc_i(0x180, 30, 1, 0, 0x73)]             # csrw satp, x30
        st += [0x1200_0073]                               # sfence.vma
    else:
        st += [_enc_i(0x302, 0, 1, 0, 0x73)]              # csrw medeleg, 0
        st += [_enc_i(0x303, 0, 1, 0, 0x73)]              # csrw mideleg, 0

    # Initialize deterministic interesting seeds in x5..x27
    init_vals = [
        0x0000_0000, 0x0000_0001, 0xFFFF_FFFF, 0x8000_0000, 0x7FFF_FFFF,
        0x1234_5678, 0xDEAD_BEEF, 0xCAFE_BABE, 0x0000_0007, 0xFFFF_FFF9,
        0x0001_0000, 0x55AA_55AA, 0xAA55_AA55, 0x0000_001F, 0x0000_0020,
        0x0F0F_0F0F, 0xF0F0_F0F0, 0x0000_1234, 0xFFFF_8000, 0x1357_9BDF,
        0x2468_ACE0, 0x0000_003F, 0x0000_0100,
    ]
    for r_idx, v in enumerate(init_vals, start=5):
        st += _li(r_idx, v ^ (seed * 0x9E3779B1))
    st += _li(2, 0x8001_0000)                             # sp = arena page 0
    st += _li(3, 0x8001_2000)                             # gp = conflict page (+8 KB)
    st += _li(28, 3)                                      # loop iterations = 3 (warms + re-runs BTB/I$/D$!)
    st += _li(29, 0x8002_F000 if mode in ("sv32_s", "sv32_u", "linux_kern") else 0x7000_0000)
    st += _li(31, TOHOST_ADDR)

    if enable_timer_irq:
        # Schedule CLINT timer interrupt 260 cycles from now & enable MIE.MTIE + MSTATUS.MIE
        st += _li(30, 0x0200_4004)                        # mtimecmp_hi = 0
        st += [_enc_s(0, 0, 30, 2)]
        st += _li(30, 0x0200_BFF8)
        st += [_enc_i(0, 30, 2, 30, 0x03)]                # mtime_lo
        st += [_enc_i(260, 30, 0, 30, 0x13)]
        st += _li(1, 0x0200_4000)
        st += [_enc_s(0, 30, 1, 2)]                       # mtimecmp_lo
        st += _li(30, 0x80)                               # MIE.MTIE
        st += [_enc_i(0x304, 30, 1, 0, 0x73)]

    # Enter target mode (M / S / U) and jump to body_start_pc!
    if mode in ("sv32_s", "linux_kern"):
        mstat = (PRIV_S << 11) | (MSTATUS_MPIE if enable_timer_irq else 0)
        st += _li(30, mstat)
        st += [_enc_i(0x300, 30, 1, 0, 0x73)]             # csrw mstatus
        st += _li(30, body_start_pc)
        st += [_enc_i(0x341, 30, 1, 0, 0x73)]             # csrw mepc
        st += [0x3020_0073]                               # mret -> S-mode!
    elif mode == "sv32_u":
        mstat = (PRIV_U << 11) | (MSTATUS_MPIE if enable_timer_irq else 0)
        st += _li(30, mstat)
        st += [_enc_i(0x300, 30, 1, 0, 0x73)]
        st += _li(30, body_start_pc)
        st += [_enc_i(0x341, 30, 1, 0, 0x73)]
        st += [0x3020_0073]                               # mret -> U-mode!
    else:
        if enable_timer_irq:
            st += _li(30, MSTATUS_MIE | (PRIV_M << 11))
            st += [_enc_i(0x300, 30, 1, 0, 0x73)]
        st += _li(30, body_start_pc)
        st += [_enc_i(0, 30, 0, 0, 0x67)]                 # jr x30

    assert len(st) * 4 <= 0x400, f"startup too big: {len(st)*4}"
    put_at(RAM_BASE, st)

    # ---- Helper mini-callees @ 0x8000_E000 (spanning multiple I-Cache sets!) ----
    callees = []
    for k in range(8):
        c_pc = 0x8000_E000 + k * 0x40  # 64B cache-line aligned
        callees.append(c_pc)
        r_a = 5 + (k % 10)
        r_b = 15 + (k % 10)
        put_at(c_pc, [
            _enc_r(0x00, 1, r_a, 4, r_b),                 # xor x_b, x_a, ra (checks ra forwarding!)
            _enc_i(k + 1, r_b, 0, r_b, 0x13),             # addi x_b, x_b, k+1
            _enc_i(0, 1, 0, 0, 0x67),                     # ret
        ])

    # ---- Randomized Body @ 0x8000_0400 ----
    work_regs = list(range(5, 28))  # x5..x27
    pc = body_start_pc
    code: list[int] = []

    def emit(w: int) -> None:
        nonlocal pc
        code.append(u32(w))
        pc += 4

    def pick_r() -> int:
        return rng.choice(work_regs)

    for blk in range(n_blocks):
        # Rotate sp / gp across 30 distinct 4 KB pages (0x8001_0000..0x8002_D000) to thrash DTLB + 2-way L1D!
        page_a = 0x8001_0000 + rng.randrange(0, 30) * 0x1000
        page_b = 0x8001_0000 + rng.randrange(0, 30) * 0x1000
        if mode in ("sv32_s", "sv32_u", "linux_kern") and rng.random() < 0.25:
            # Also alias into 4 MB superpage VA 0xC001_xxxx -> PA 0x8001_xxxx (VIPT + superpage check!)
            page_b = (page_b - 0x8000_0000) + 0xC000_0000
        for w in _li(2, page_a): emit(w)
        for w in _li(3, page_b): emit(w)

        if mode == "linux_kern" and (blk % 5 == 0):
            # Linux switch_mm() + cross-4KB-page unaligned (valid->faulting & valid->valid) + misaligned AMO/JALR!
            satp_val = 0x8008_0032 if ((blk // 5) & 1) else 0x8008_0030
            for w in _li(4, satp_val): emit(w)
            emit(_enc_i(0x180, 4, 1, 0, 0x73))            # csrw satp, x4 (switch PT #A <-> PT #B!)
            emit(0x1200_0073)                             # sfence.vma
            # Cross-4KB-page split load/store across valid page 0x8001_5FFC -> 0x8001_6000!
            for w in _li(4, 0x8001_5FFE): emit(w)
            emit(_enc_s(0, pick_r(), 4, 2))               # sw crossing 4 KB page boundary!
            emit(_enc_i(0, 4, 2, pick_r(), 0x03))         # lw crossing 4 KB page boundary!
            # Cross-4KB-page split load where head (0x8002_EFFC) is VALID and tail (0x8002_F000) PAGE-FAULTS!
            for w in _li(4, 0x8002_EFFE): emit(w)
            emit(_enc_i(0, 4, 2, pick_r(), 0x03))         # MUST report CAUSE_LOAD_PAGE(13), stval=0x8002_F000!
            # Misaligned AMO & misaligned JALR right behind cold load miss!
            for w in _li(4, 0x8001_3002): emit(w)
            emit(_enc_i(0, 2, 2, pick_r(), 0x03))         # cold load
            emit(_enc_r(0x00 << 2, pick_r(), 4, 2, pick_r(), 0x2F))  # misaligned AMOADD -> CAUSE_STORE_MISALIGN(6)!
            emit(_enc_i(0, 3, 2, pick_r(), 0x03))         # cold load
            emit(_enc_i(0, 4, 0, 1, 0x67))                # misaligned JALR (0x8001_3002) -> CAUSE_INSN_MISALIGN(0)!
            # Toggle sstatus.SUM briefly to read U=1 page 0x8002_F000 then clear SUM!
            for w in _li(4, MSTATUS_SUM): emit(w)
            emit(_enc_i(0x100, 4, 2, 0, 0x73))            # csrs sstatus, SUM
            emit(_enc_i(0, 29, 2, pick_r(), 0x03))        # lw from U=1 RO page -> SUCCEEDS with SUM=1!
            emit(_enc_i(0x100, 4, 3, 0, 0x73))            # csrc sstatus, SUM
            emit(_enc_i(0, 29, 2, pick_r(), 0x03))        # lw from U=1 page -> FAULTS (Cause 13) with SUM=0!

        # Emit 8..16 dense mixed instructions per block with deliberate hazard adjacency!
        blk_len = rng.randint(8, 16)
        i = 0
        while i < blk_len:
            kind = rng.choices(
                ["alu", "imm", "load", "store", "unaligned", "muldiv", "amo", "call_after_mem",
                 "branch", "fault_pair", "fence", "csr"],
                weights=[18, 12, 14, 14, 7, 10, 10, 8, 8, 4, 2, 3],
            )[0]
            rd, rs1, rs2 = pick_r(), pick_r(), pick_r()
            base = rng.choice([2, 3])
            off_aligned = rng.randrange(0, 256, 4)

            if kind == "alu":
                ops = [(0, 0), (0x20, 0), (0, 1), (0, 2), (0, 3), (0, 4), (0, 5), (0x20, 5), (0, 6), (0, 7)]
                f7, f3 = rng.choice(ops)
                emit(_enc_r(f7, rs2, rs1, f3, rd))
            elif kind == "imm":
                f3 = rng.choice([0, 2, 3, 4, 6, 7, 1, 5])
                if f3 == 1:
                    emit(_enc_i(rng.randrange(0, 32), rs1, 1, rd, 0x13))
                elif f3 == 5:
                    emit(_enc_i((rng.choice([0, 0x400]) | rng.randrange(0, 32)), rs1, 5, rd, 0x13))
                else:
                    emit(_enc_i(rng.randint(-2048, 2047), rs1, f3, rd, 0x13))
            elif kind == "load":
                f3 = rng.choice([0, 1, 2, 4, 5])
                emit(_enc_i(off_aligned, base, f3, rd, 0x03))
                # Frequently follow load directly with ALU/MUL using rd (load-use / L0D fast-load stress!)
                if rng.random() < 0.6:
                    emit(_enc_r(0, rs2, rd, rng.choice([0, 4, 6]), pick_r()))
                    i += 1
            elif kind == "store":
                f3 = rng.choice([0, 1, 2])
                emit(_enc_s(off_aligned, rs2, base, f3))
                # Store-to-load forwarding / same-word stress
                if rng.random() < 0.5:
                    emit(_enc_i(off_aligned, base, rng.choice([0, 1, 2, 4, 5]), rd, 0x03))
                    i += 1
            elif kind == "unaligned":
                off_u = rng.randrange(0, 252)  # arbitrary byte offset (hits split loads/stores!)
                if rng.random() < 0.5:
                    emit(_enc_s(off_u, rs2, base, rng.choice([1, 2])))
                else:
                    emit(_enc_i(off_u, base, rng.choice([1, 2, 5]), rd, 0x03))
            elif kind == "muldiv":
                # Frequently pair right after a cold load/store (stresses Bug #5 ex_hold!)
                if rng.random() < 0.5:
                    if rng.random() < 0.5:
                        emit(_enc_s(off_aligned, rs2, base, 2))
                    else:
                        emit(_enc_i(off_aligned, base, 2, pick_r(), 0x03))
                    i += 1
                f3 = rng.randrange(0, 8)
                emit(_enc_r(0x01, rs2, rs1, f3, rd))
            elif kind == "amo":
                # Keep aligned word address in x4 = base + off_aligned
                emit(_enc_i(off_aligned, base, 0, 4, 0x13))
                if rng.random() < 0.45:
                    # LR.W -> optional intervening store -> SC.W!
                    emit(_enc_r(0x02 << 2, 0, 4, 2, rd, 0x2F))
                    if rng.random() < 0.35:
                        emit(_enc_s(off_aligned, rs2, base, 2))  # clobbers reservation!
                    emit(_enc_r(0x03 << 2, rs2, 4, 2, pick_r(), 0x2F))
                    i += 2
                else:
                    f5 = rng.choice([0x00, 0x01, 0x04, 0x08, 0x0C, 0x10, 0x14, 0x18, 0x1C])
                    emit(_enc_r(f5 << 2, rs2, 4, 2, rd, 0x2F))
                    i += 1
            elif kind == "call_after_mem":
                # Directly stresses Bug #1 (cold sw/lw + jal/jalr)!
                tgt = rng.choice(callees)
                if rng.random() < 0.5:
                    emit(_enc_s(off_aligned, rs2, base, 2))
                    emit(_enc_j(tgt - pc, 1))             # jal ra, callee
                else:
                    for w in _li(4, tgt): emit(w)
                    emit(_enc_i(off_aligned, base, 2, rd, 0x03))
                    emit(_enc_i(0, 4, 0, 1, 0x67))        # jalr ra, x4, 0
                i += 2
            elif kind == "branch":
                f3 = rng.choice([0, 1, 4, 5, 6, 7])
                skip = rng.choice([8, 12])
                emit(_enc_b(skip, rs2, rs1, f3))
                for _ in range((skip // 4) - 1):
                    emit(_enc_r(0, pick_r(), pick_r(), rng.choice([0, 4]), pick_r()))
                i += skip // 4
            elif kind == "fault_pair":
                # Stresses Bug #2 & Bug #4: faulting load/store + illegal or div!
                sub = rng.randrange(0, 3)
                if sub == 0:
                    emit(_enc_i(0, 29, 2, rd, 0x03))      # faulting lw (Access or Page Fault!)
                    emit(0xFFFF_FFFF)                     # younger illegal (must not preempt!)
                elif sub == 1:
                    emit(_enc_i(0, 29, 2, rd, 0x03))      # faulting lw
                    emit(0x0000_0013)                     # nop
                    emit(_enc_r(0x01, rs2, rs1, 4, pick_r()))  # younger div cancelled by wb_fault!
                else:
                    emit(_enc_s(0, rs2, 29, 2))           # faulting sw
                    emit(_enc_r(0x00, rs2, rs1, 0, rd))
                i += 2
            elif kind == "fence":
                if mode in ("sv32_s", "linux_kern"):
                    emit(0x1200_0073)                     # sfence.vma
                else:
                    emit(0x0000_100F)                     # fence.i
            elif kind == "csr":
                if mode == "bare":
                    emit(_enc_i(0x340, rs1, 1, rd, 0x73)) # csrrw rd, mscratch, rs1
                elif mode in ("sv32_s", "linux_kern"):
                    emit(_enc_i(0x140, rs1, 1, rd, 0x73)) # csrrw rd, sscratch, rs1
                else:
                    emit(0x0000_0073)                     # U-mode ecall -> S-mode handler -> sret!
            i += 1

    # Loop back `x28` times so BTB/BHT/RAS/I$/D$/L0D/TLB run both cold AND warm passes!
    emit(_enc_i(-1, 28, 0, 28, 0x13))                     # addi x28, x28, -1
    # Need long branch if distance > 4 KB: bne x28, x0, +8; j done; j body_start_pc
    emit(_enc_b(8, 0, 28, 0))                             # beq x28, x0, +8 (done)
    emit(_enc_j(body_start_pc - pc, 0))                   # j body_start_pc

    # Disable timer IRQ before exit & write tohost = 1 + fence.i
    if mode == "bare":
        emit(_enc_i(0x304, 0, 1, 0, 0x73))                # csrw mie, 0
    emit(_enc_i(1, 0, 0, 30, 0x13))                       # addi x30, x0, 1
    emit(_enc_s(0, 30, 31, 2))                            # sw x30, 0(x31) -> tohost=1
    emit(0x0000_100F)                                     # fence.i
    emit(_enc_j(0, 0))                                    # spin

    assert pc < 0x8000_E000, f"fuzz body overflowed into callees: 0x{pc:08x}"
    put_at(body_start_pc, code)

    out_hex.write_text("\n".join(f"{w:08x}" for w in mem) + "\n", encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description="RV32IMA-Sv32 Golden ISS Difftest + Stress Fuzzer")
    ap.add_argument("--existing", action="store_true", help="Difftest existing SoC/Priv/Sv32/Hazard binaries")
    ap.add_argument("--fuzz", action="store_true", help="Run randomized multi-latency RV32IMA+Sv32+IRQ fuzz suite")
    ap.add_argument("--all", action="store_true", help="Run existing + fuzz across both radix-2 and DIV_RADIX4")
    ap.add_argument("--radix4", action="store_true", help="Use DIV_RADIX4 mode only")
    ap.add_argument("--seeds", type=int, default=2, help="Number of random seeds per fuzz profile (default: 2)")
    args = ap.parse_args()

    if not (args.existing or args.fuzz or args.all):
        args.all = True

    vivado_bin = verify.find_vivado_bin()
    if vivado_bin is None:
        print("ERROR: Vivado xsim not found")
        return 1

    modes = [[], ["DIV_RADIX4"]] if args.all else ([["DIV_RADIX4"]] if args.radix4 else [[]])
    work_root = Path(tempfile.gettempdir()) / f"nexys4_difftest_{os.getpid()}"
    shutil.rmtree(work_root, ignore_errors=True)
    work_root.mkdir(parents=True, exist_ok=True)

    total_retired = 0
    total_traps = 0
    total_runs = 0
    try:
        for defines in modes:
            mlabel = ",".join(defines) if defines else "default(radix-2)"
            print(f"\n=== Compiling tb_difftest [xsim | {mlabel}] ===")
            snap = compile_difftest(vivado_bin, work_root, defines)

            if args.existing or args.all:
                existing_tests = [
                    ("pipe_hazards", ROOT / "sim/prog/pipe_hazards.hex", 4, 1),
                    ("priv_s",       ROOT / "sim/prog/priv_s.hex",       4, 1),
                    ("sv32_test",    ROOT / "sim/prog/sv32_test.hex",    4, 1),
                    ("rv32ima_bench", ROOT / "sw/bench/rv32ima_bench.hex", 4, 1),
                ]
                for name, hexp, lat, exp_th in existing_tests:
                    if not hexp.exists():
                        continue
                    ok, info, nret, ntrp = run_and_diff(vivado_bin, work_root, snap, hexp, f"{name}_{mlabel}", lat, 800000, exp_th)
                    total_runs += 1
                    print(f"  [{'PASS' if ok else 'FAIL'}] {name:<22} ({info})")
                    if not ok:
                        return 1
                    total_retired += nret
                    total_traps += ntrp

            if args.fuzz or args.all:
                profiles = [
                    ("fuzz_bare",       "bare",       False, [1, 4, 7]),
                    ("fuzz_sv32_s",     "sv32_s",     False, [1, 4]),
                    ("fuzz_sv32_u",     "sv32_u",     False, [4]),
                    ("fuzz_irq_m",      "bare",       True,  [4]),
                    ("fuzz_irq_sv32",   "sv32_s",     True,  [4]),
                    ("fuzz_linux_kern", "linux_kern", True,  [1, 4, 7]),
                ]
                for pname, pmode, pirq, lats in profiles:
                    for s_i in range(args.seeds):
                        seed = 202600 + s_i * 37 + len(pname)
                        fhex = work_root / f"{pname}_s{seed}.hex"
                        generate_fuzz_hex(fhex, seed=seed, mode=pmode, n_blocks=160, enable_timer_irq=pirq)
                        for lat in lats:
                            tname = f"{pname}_s{seed}_lat{lat}"
                            ok, info, nret, ntrp = run_and_diff(vivado_bin, work_root, snap, fhex, f"{tname}_{mlabel}", lat, 1200000, 1)
                            total_runs += 1
                            print(f"  [{'PASS' if ok else 'FAIL'}] {tname:<28} ({info})")
                            if not ok:
                                fail_copy = Path(tempfile.gettempdir()) / f"FAILED_{tname}.hex"
                                shutil.copy2(fhex, fail_copy)
                                print(f"  Saved failing image to: {fail_copy}")
                                return 1
                            total_retired += nret
                            total_traps += ntrp

        print(f"\n==================================================================")
        print(f"  DIFFTEST RESULT : PASS ({total_runs}/{total_runs} runs)")
        print(f"  Total Verified  : {total_retired:,} retired instructions, {total_traps:,} traps/IRQs")
        print(f"==================================================================")
        return 0
    finally:
        shutil.rmtree(work_root, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
