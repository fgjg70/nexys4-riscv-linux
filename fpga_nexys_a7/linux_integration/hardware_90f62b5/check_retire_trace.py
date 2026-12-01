from pathlib import Path
import struct

work = Path(__file__).resolve().parent
memory = bytearray(1024 * 1024)
position = 0
for line in (work / 'opensbi_probe.hex').read_text().splitlines():
    if line.startswith('@'):
        position = int(line[1:], 16) * 4
    else:
        struct.pack_into('<I', memory, position, int(line, 16))
        position += 4
registers = [0] * 32
registers[11] = 0x800a0000
expected_pc = 0x80080000
mask = 0xffffffff
history = []
def signed(value, bits=32):
    return value - (1 << bits) if value & (1 << (bits - 1)) else value
def load(address, length):
    offset = address - 0x80000000
    if offset < 0 or offset + length > len(memory):
        raise RuntimeError(f'Unmapped address {address:08x}')
    return int.from_bytes(memory[offset:offset + length], 'little')
for index, line in enumerate((work / 'uart_retire_trace.txt').read_text().splitlines()):
    fields = line.split()
    pc, actual_rd, actual_data = (int(field, 16) for field in fields[:3])
    writes = fields[3] == '1'
    if pc != expected_pc:
        print('\n'.join(history[-12:]))
        raise RuntimeError(f'Instruction {index}: expected PC {expected_pc:08x}, actual {pc:08x}')
    instruction = load(pc, 4)
    opcode = instruction & 127
    destination = (instruction >> 7) & 31
    function = (instruction >> 12) & 7
    first = registers[(instruction >> 15) & 31]
    second = registers[(instruction >> 20) & 31]
    immediate = signed(instruction >> 20, 12)
    expected_pc = (pc + 4) & mask
    value = None
    if opcode == 0x37:
        value = instruction & 0xfffff000
    elif opcode == 0x17:
        value = pc + (instruction & 0xfffff000)
    elif opcode == 0x6f:
        displacement = ((instruction >> 31) << 20) | (((instruction >> 12) & 255) << 12) | (((instruction >> 20) & 1) << 11) | (((instruction >> 21) & 1023) << 1)
        value = pc + 4
        expected_pc = (pc + signed(displacement, 21)) & mask
    elif opcode == 0x67:
        value = pc + 4
        expected_pc = (first + immediate) & mask & ~1
    elif opcode == 0x63:
        displacement = ((instruction >> 31) << 12) | (((instruction >> 7) & 1) << 11) | (((instruction >> 25) & 63) << 5) | (((instruction >> 8) & 15) << 1)
        taken = {0: first == second, 1: first != second, 4: signed(first) < signed(second), 5: signed(first) >= signed(second), 6: first < second, 7: first >= second}[function]
        if taken:
            expected_pc = (pc + signed(displacement, 13)) & mask
    elif opcode == 0x03:
        length = 1 << (function & 3)
        value = load((first + immediate) & mask, length)
        if function < 4:
            value = signed(value, length * 8)
    elif opcode == 0x23:
        displacement = signed(((instruction >> 25) << 5) | ((instruction >> 7) & 31), 12)
        address = (first + displacement) & mask
        length = 1 << function
        offset = address - 0x80000000
        memory[offset:offset + length] = (second & ((1 << (length * 8)) - 1)).to_bytes(length, 'little')
    elif opcode == 0x13:
        shift = (instruction >> 20) & 31
        value = {0: lambda: first + immediate, 1: lambda: first << shift, 2: lambda: int(signed(first) < immediate), 3: lambda: int(first < (immediate & mask)), 4: lambda: first ^ immediate, 5: lambda: signed(first) >> shift if instruction & (1 << 30) else first >> shift, 6: lambda: first | immediate, 7: lambda: first & immediate}[function]()
    elif opcode == 0x33:
        if (instruction >> 25) == 1:
            value = {0: lambda: first * second, 3: lambda: (first * second) >> 32, 5: lambda: mask if second == 0 else first // second, 7: lambda: first if second == 0 else first % second}[function]()
        else:
            value = {0: lambda: first - second if instruction & (1 << 30) else first + second, 1: lambda: first << (second & 31), 2: lambda: int(signed(first) < signed(second)), 3: lambda: int(first < second), 4: lambda: first ^ second, 5: lambda: signed(first) >> (second & 31) if instruction & (1 << 30) else first >> (second & 31), 6: lambda: first | second, 7: lambda: first & second}[function]()
    elif opcode == 0x0f:
        pass
    else:
        raise RuntimeError(f'Unsupported instruction {instruction:08x} at {pc:08x}')
    message = f'{index}: {pc:08x} {instruction:08x} rs1={first:08x} rs2={second:08x} wb={actual_rd}:{actual_data:08x}'
    history.append(message)
    if value is not None and destination:
        value &= mask
        if not writes or actual_rd != destination or actual_data != value:
            print('\n'.join(history[-15:]))
            raise RuntimeError(f'Expected x{destination}={value:08x}, got x{actual_rd}={actual_data:08x}')
        registers[destination] = value
print(f'All {len(history)} retired instructions matched RV32 reference execution')
