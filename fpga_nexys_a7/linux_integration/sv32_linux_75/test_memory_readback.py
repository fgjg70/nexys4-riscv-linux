import serial,time,struct,subprocess
from pathlib import Path
b=Path(r'C:\Users\chenq\Desktop\RISCV\FPGA-main\fpga_nexys_a7\linux_integration\sv32_linux_75')
with serial.Serial('COM20',115200,timeout=.5) as s:
 subprocess.Popen([r'E:\Vivado\2018.3\bin\vivado.bat','-mode','batch','-source',str(b/'load_jtag.tcl')],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
 received=b'';end=time.monotonic()+50
 while b'Waiting NX4U' not in received and time.monotonic()<end:received+=s.read(256)
 if b'Waiting NX4U' not in received:raise RuntimeError('No bootloader')
 time.sleep(.5);s.reset_input_buffer();code=(b/'readback.bin').read_bytes()
 s.write(b'NX4U'+struct.pack('<IIII',0x80300000,len(code),0x80300000,0))
 for i in range(0,len(code),8):s.write(code[i:i+8]);time.sleep(.006)
 s.flush()
 s.timeout=8;c=s.read(4)
 if len(c)!=4 or struct.unpack('<I',c)[0] != sum(code):raise RuntimeError('bad checksum '+c.hex())
 s.timeout=.5;end=time.monotonic()+12;received=b''
 while time.monotonic()<end:received+=s.read(256)
 marker=b'[BOOT] Jump 0x80300000\r\n';pos=received.find(marker)
 if pos<0:raise RuntimeError('No jump '+repr(received))
 result=received[pos+len(marker):]
 original=(b/'linux-6.19.5.Image').read_bytes()
 expected=b''.join(original[x:x+16] for x in [0x3d3230,0x8d3230,0xdd3230])
 print('Expected:',expected.hex(),'Received:',result.hex(),'Matches:',result==expected,flush=True)
 (b/'memory_readback.log').write_text('expected='+expected.hex()+'\nreceived='+result.hex()+'\n',encoding='ascii')
