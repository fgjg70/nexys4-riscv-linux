import serial, time, struct, subprocess
from pathlib import Path
base=Path(r'C:\Users\chenq\Desktop\RISCV\FPGA-main\fpga_nexys_a7\linux_integration\sv32_linux_75')
with serial.Serial('COM20',115200,timeout=.5,write_timeout=10) as port:
 proc=subprocess.Popen([r'E:\Vivado\2018.3\bin\vivado.bat','-mode','batch','-source',str(base/'load_jtag.tcl')],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
 data=b''; end=time.monotonic()+45
 while b'Waiting NX4U' not in data and time.monotonic()<end: data+=port.read(256)
 print('BOOTROM',repr(data),flush=True)
 if b'Waiting NX4U' not in data: raise RuntimeError('No loader')
 time.sleep(.5)
 code=struct.pack('<IIII',0x100002b7,0x05800313,0x0062a023,0x0000006f)
 port.write(b'NX4U'+struct.pack('<IIII',0x80000000,len(code),0x80000000,0)+code)
 port.flush(); result=port.read(4)
 print('SUM',result.hex(),hex(sum(code)),flush=True)
 end=time.monotonic()+12
 data=b''
 while time.monotonic()<end: data+=port.read(256)
 print('RESULT',repr(data),flush=True)
