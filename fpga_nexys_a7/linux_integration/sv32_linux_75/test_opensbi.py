import serial, time, struct
from pathlib import Path
base=Path(r'C:\Users\chenq\Desktop\RISCV\FPGA-main\fpga_nexys_a7\linux_integration')
items=[(base/'sv32_linux_75/nexys4_75mhz_test.dtb',0x82200000,0,0),(base/'opensbi-1.5.1/build/platform/generic/firmware/fw_jump.bin',0x80000000,0x80000000,0x82200000)]
with serial.Serial('COM20',115200,timeout=12,write_timeout=60) as port:
 for path,addr,entry,dtb in items:
  data=path.read_bytes()
  print('Sending',path.name,len(data),flush=True)
  port.write(b'NX4U'+struct.pack('<IIII',addr,len(data),entry,dtb))
  for i in range(0,len(data),1024): port.write(data[i:i+1024])
  port.flush()
  result=port.read(4)
  if len(result)!=4 or struct.unpack('<I',result)[0] != sum(data)&0xffffffff: raise RuntimeError(f'checksum failed {result.hex()} expected {sum(data)&0xffffffff:08x}')
  print('Verified',path.name,flush=True)
 port.timeout=0.5
 end=time.monotonic()+30
 with (base/'sv32_linux_75/opensbi_test.log').open('wb') as log:
  while time.monotonic()<end:
   data=port.read(512)
   if data: log.write(data);log.flush();print(data.decode('ascii',errors='replace'),end='',flush=True)
