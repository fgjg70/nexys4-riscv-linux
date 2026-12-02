import argparse
from collections import deque
from pathlib import Path
import struct


ROOT = Path(__file__).resolve().parent
parser = argparse.ArgumentParser()
parser.add_argument('--trace-dir', type=Path, default=ROOT / 'hardware_4cff6a5/linux_sim')
args = parser.parse_args()
work = args.trace_dir.resolve()
memory = bytearray(128*1024*1024)
for address, path in [
    (0x80000000, ROOT / 'opensbi-1.5.1/build/platform/generic/firmware/fw_jump.bin'),
    (0x80400000, ROOT / 'sv32_linux_75/linux-6.19.5.Image'),
]:
    data = path.read_bytes()
    memory[address-0x80000000:address-0x80000000+len(data)] = data
fdt_data = b''.join(struct.pack('<I',int(line,16)) for line in (work / 'initial_fdt.hex').read_text().splitlines())
memory[0x2200000:0x2200000+len(fdt_data)] = fdt_data
registers = [int(line,16) for line in (work / 'initial_registers.txt').read_text().splitlines()]
if len(registers) != 32:
    raise RuntimeError('The kernel has not reached the first instruction')
observed = registers.copy()
expected_pc = 0x80400000
mask = 0xffffffff
satp = 0
reservation = None
firmware_call = False
csrs = {}
history = deque(maxlen=20)
checked = 0

def signed(value, bits=32):
    return value-(1<<bits) if value & (1<<(bits-1)) else value

def physical_load(address, length):
    offset = address-0x80000000
    if offset < 0 or offset+length > len(memory):
        raise RuntimeError(f'Unmapped physical read {address:08x}')
    return int.from_bytes(memory[offset:offset+length],'little')

def translate(address):
    if not satp & 0x80000000:
        return address
    table = (satp & 0x3fffff)<<12
    for level in [1,0]:
        pte = physical_load(table+((address>>(12+10*level))&1023)*4,4)
        if not pte & 1 or (pte & 6) == 4:
            raise RuntimeError(f'Unmapped virtual address {address:08x}: PTE={pte:08x}')
        if pte & 10:
            return ((pte>>10)<<12 & ~((1<<(12+10*level))-1)) | (address & ((1<<(12+10*level))-1))
        table = (pte>>10)<<12
    raise RuntimeError(f'Invalid page table for {address:08x}')

def load(address, length):
    return physical_load(translate(address),length)

def fetch(address):
    if 0x80000000 <= address < 0x88000000:
        return physical_load(address,4)
    return load(address,4)

def store(address, length, value):
    global reservation
    physical = translate(address)
    offset = physical-0x80000000
    if offset < 0 or offset+length > len(memory):
        raise RuntimeError(f'Unmapped physical store {physical:08x}')
    memory[offset:offset+length] = (value & ((1<<(length*8))-1)).to_bytes(length,'little')
    if reservation == physical & ~3:
        reservation = None

def fail(message):
    print('\n'.join(history))
    raise RuntimeError(message)

with (work / 'retire.txt').open() as trace:
    for index,line in enumerate(trace):
        fields = line.split()
        if len(fields) != 6:
            continue
        pc, actual_rd, actual_data = [int(field,16) for field in fields[:3]]
        writes = fields[3] == '1'
        satp = int(fields[4],16)
        in_firmware = 0x80000000 <= pc < 0x80400000
        if in_firmware:
            if not firmware_call:
                instruction = fetch(expected_pc)
                if instruction != 0x73:
                    fail(f'Unexpected firmware entry {pc:08x}, expected {expected_pc:08x} instruction {instruction:08x}')
                expected_pc = (expected_pc+4)&mask
                firmware_call = True
                reservation = None
            if writes and actual_rd:
                observed[actual_rd] = actual_data
            continue
        if firmware_call:
            for register_index in range(1,32):
                if register_index not in [10,11] and observed[register_index] != registers[register_index]:
                    fail(f'SBI changed x{register_index}: expected {registers[register_index]:08x}, actual {observed[register_index]:08x}')
            registers[10:12] = observed[10:12]
            firmware_call = False
        if pc != expected_pc:
            try:
                load(expected_pc,4)
            except RuntimeError:
                if pc == csrs.get(0x105):
                    expected_pc = pc
                    reservation = None
            if pc != expected_pc:
                fail(f'Instruction {index}: expected PC {expected_pc:08x}, actual {pc:08x}')
        instruction = fetch(pc)
        opcode = instruction & 127
        destination = (instruction>>7)&31
        function = (instruction>>12)&7
        first = registers[(instruction>>15)&31]
        second = registers[(instruction>>20)&31]
        immediate = signed(instruction>>20,12)
        expected_pc = (pc+4)&mask
        value = None
        if opcode == 0x37:
            value = instruction & 0xfffff000
        elif opcode == 0x17:
            value = pc+(instruction & 0xfffff000)
        elif opcode == 0x6f:
            displacement = ((instruction>>31)<<20)|(((instruction>>12)&255)<<12)|(((instruction>>20)&1)<<11)|(((instruction>>21)&1023)<<1)
            value = pc+4
            expected_pc = (pc+signed(displacement,21))&mask
        elif opcode == 0x67:
            value = pc+4
            expected_pc = (first+immediate)&mask&~1
        elif opcode == 0x63:
            displacement = ((instruction>>31)<<12)|(((instruction>>7)&1)<<11)|(((instruction>>25)&63)<<5)|(((instruction>>8)&15)<<1)
            taken = {0:first==second,1:first!=second,4:signed(first)<signed(second),5:signed(first)>=signed(second),6:first<second,7:first>=second}[function]
            if taken:
                expected_pc = (pc+signed(displacement,13))&mask
        elif opcode == 0x03:
            length = 1<<(function&3)
            address = (first+immediate)&mask
            physical = translate(address)
            value = actual_data if physical < 0x80000000 else physical_load(physical,length)
            if function < 4:
                value = signed(value,length*8)
        elif opcode == 0x23:
            displacement = signed(((instruction>>25)<<5)|((instruction>>7)&31),12)
            address = (first+displacement)&mask
            if translate(address) >= 0x80000000:
                store(address,1<<function,second)
        elif opcode == 0x13:
            shift = (instruction>>20)&31
            value = {0:lambda:first+immediate,1:lambda:first<<shift,2:lambda:int(signed(first)<immediate),3:lambda:int(first<(immediate&mask)),4:lambda:first^immediate,5:lambda:signed(first)>>shift if instruction&(1<<30) else first>>shift,6:lambda:first|immediate,7:lambda:first&immediate}[function]()
        elif opcode == 0x33:
            shift = second&31
            if instruction>>25 == 1:
                quotient = abs(signed(first))//abs(signed(second)) if second else 0
                if (signed(first)<0) != (signed(second)<0):
                    quotient = -quotient
                value = {0:lambda:first*second,1:lambda:(signed(first)*signed(second))>>32,2:lambda:(signed(first)*second)>>32,3:lambda:(first*second)>>32,4:lambda:mask if not second else quotient,5:lambda:mask if not second else first//second,6:lambda:first if not second else signed(first)-quotient*signed(second),7:lambda:first if not second else first%second}[function]()
            else:
                value = {0:lambda:first-second if instruction&(1<<30) else first+second,1:lambda:first<<shift,2:lambda:int(signed(first)<signed(second)),3:lambda:int(first<second),4:lambda:first^second,5:lambda:signed(first)>>shift if instruction&(1<<30) else first>>shift,6:lambda:first|second,7:lambda:first&second}[function]()
        elif opcode == 0x2f:
            operation = (instruction>>27)&31
            physical = translate(first)
            previous = load(first,4)
            if operation == 2:
                reservation = physical
                value = previous
            elif operation == 3:
                success = reservation == physical
                value = 0 if success else 1
                reservation = None
                if success:
                    store(first,4,second)
            else:
                updated = {0:lambda:previous+second,1:lambda:second,4:lambda:previous^second,8:lambda:previous|second,12:lambda:previous&second,16:lambda:min(signed(previous),signed(second)),20:lambda:max(signed(previous),signed(second)),24:lambda:min(previous,second),28:lambda:max(previous,second)}[operation]()
                value = previous
                store(first,4,updated)
        elif opcode == 0x73:
            if function:
                csr = instruction>>20
                source_value = ((instruction>>15)&31) if function&4 else first
                old_value = actual_data if destination else csrs.get(csr,0)
                command = function&3
                csrs[csr] = source_value if command == 1 else old_value|source_value if command == 2 else old_value&~source_value
                value = actual_data
                if csr == 0x180:
                    reservation = None
            elif instruction&0xfe007fff == 0x12000073:
                reservation = None
            elif instruction != 0x10500073:
                fail(f'Unsupported SYSTEM instruction {instruction:08x} at {pc:08x}')
        elif opcode != 0x0f:
            fail(f'Unsupported instruction {instruction:08x} at {pc:08x}')
        history.append(f'{index}: {pc:08x} {instruction:08x} rs1={first:08x} rs2={second:08x} wb={actual_rd}:{actual_data:08x} satp={satp:08x}')
        if value is not None and destination:
            value &= mask
            if not writes or actual_rd != destination or actual_data != value:
                fail(f'Expected x{destination}={value:08x}, got x{actual_rd}={actual_data:08x}')
            registers[destination] = value
        if writes and actual_rd:
            observed[actual_rd] = actual_data
        checked += 1
print(f'Matched {checked} kernel instructions; CSR/MMIO read results are supplied by the trace')
