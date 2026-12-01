import serial,time,struct
from pathlib import Path
b=Path(r'C:\Users\chenq\Desktop\RISCV\FPGA-main\fpga_nexys_a7\linux_integration\sv32_linux_75')
with serial.Serial('COM20',115200,timeout=.5) as s:
 time.sleep(.5);s.reset_input_buffer();code=(b/'read_dtb.bin').read_bytes()
 s.write(b'NX4U'+struct.pack('<IIII',0x80300000,len(code),0x80300000,0))
 for i in range(0,len(code),8):s.write(code[i:i+8]);time.sleep(.006)
 s.flush();s.timeout=8;c=s.read(4)
 if len(c)!=4 or struct.unpack('<I',c)[0]!=sum(code):raise RuntimeError('checksum '+c.hex())
 data=b'';end=time.monotonic()+35;s.timeout=.5
 while time.monotonic()<end and len(data)<4150:data+=s.read(4096)
 marker=b'[BOOT] Jump 0x80300000\r\n';pos=data.find(marker)
 if pos<0:raise RuntimeError(repr(data[:100]))
 data=data[pos+len(marker):]
 (b/'dtb_after_opensbi.bin').write_bytes(data)
 print('read bytes',len(data),'header',data[:40].hex(),flush=True)
