import serial,time,struct
from pathlib import Path
base=Path(r'C:\Users\chenq\Desktop\RISCV\FPGA-main\fpga_nexys_a7\linux_integration')
w=base/'sv32_linux_75'
firmware=(base/'opensbi-1.5.1/build/platform/generic/firmware/fw_jump.bin').read_bytes()
dtb=(w/'nexys4_75mhz_test.dtb').read_bytes()
verifier=(w/'verify_firmware.bin').read_bytes()
print('Expected firmware',len(firmware),hex(sum(firmware)&0xffffffff),'dtb',len(dtb),hex(sum(dtb)&0xffffffff),flush=True)
with serial.Serial('COM20',115200,timeout=.5,write_timeout=60) as port:
 time.sleep(.5);port.reset_input_buffer()
 for b,addr,entry in [(dtb,0x82200000,0),(firmware,0x80000000,0),(verifier,0x80300000,0x80300000)]:
  print('Sending',hex(addr),len(b),flush=True)
  port.write(b'NX4U'+struct.pack('<IIII',addr,len(b),entry,0))
  for i in range(0,len(b),32):
   port.write(b[i:i+32]);time.sleep(.004)
  port.flush();port.timeout=12;result=port.read(4);port.timeout=.5
  if len(result)!=4 or struct.unpack('<I',result)[0] != sum(b)&0xffffffff:raise RuntimeError(f'Upload checksum {result.hex()}')
  print('Received upload checksum',flush=True)
 data=b'';end=time.monotonic()+60
 while time.monotonic()<end:data+=port.read(256)
 (w/'firmware_memory_verify.log').write_bytes(data)
 print('Memory verifier and firmware output',repr(data),flush=True)
