import serial,time,struct,subprocess,sys
from pathlib import Path
base=Path(r'C:\Users\chenq\Desktop\RISCV\FPGA-main\fpga_nexys_a7\linux_integration')
work=base/'sv32_linux_75'
log=(work/'linux_boot_test.log').open('ab',buffering=0)
def note(s):
 print(s,flush=True);log.write((s+'\n').encode())
def send(port,data,addr,entry=0,dtb=0):
 expected=sum(data)&0xffffffff
 for attempt in range(1,4):
  port.write(b'NX4U'+struct.pack('<IIII',addr,len(data),entry,dtb))
  for i in range(0,len(data),64):
   port.write(data[i:i+64]);time.sleep(.006)
  port.flush()
  port.timeout=10
  result=port.read(4)
  if len(result)!=4: raise RuntimeError(f'checksum timeout at {addr:08x}, got {result.hex()}')
  got=struct.unpack('<I',result)[0]
  if got==expected:return
  note(f'Checksum mismatch at {addr:08x}, retry {attempt}: {got:08x} != {expected:08x}')
 raise RuntimeError('repeated checksum mismatch')
with serial.Serial('COM20',115200,timeout=.5,write_timeout=60) as port:
 subprocess.Popen([r'E:\Vivado\2018.3\bin\vivado.bat','-mode','batch','-source',str(work/'load_jtag.tcl')],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
 data=b'';end=time.monotonic()+50
 while b'Waiting NX4U' not in data and time.monotonic()<end:data+=port.read(256)
 note('BootROM '+repr(data))
 if b'Waiting NX4U' not in data:raise RuntimeError('BootROM not ready')
 time.sleep(.5)
 port.reset_input_buffer()
 dtb=(work/'nexys4_75mhz_test.dtb').read_bytes();send(port,dtb,0x82200000)
 kernel=(work/'linux-6.19.5.Image').read_bytes()
 start=time.monotonic();chunk=16384
 note(f'Transferring Linux kernel {len(kernel)} bytes')
 for off in range(0,len(kernel),chunk):
  send(port,kernel[off:off+chunk],0x80400000+off)
  if (off//chunk)%32==31 or off+chunk>=len(kernel):
   done=min(off+chunk,len(kernel));note(f'Kernel transfer {done}/{len(kernel)} ({100*done/len(kernel):.1f}%), elapsed {time.monotonic()-start:.0f}s')
 fw=(base/'opensbi-1.5.1/build/platform/generic/firmware/fw_jump.bin').read_bytes()
 note(f'Transferring OpenSBI {len(fw)} bytes')
 send(port,fw,0x80000000,0x80000000,0x82200000)
 note('All chunks verified, observing boot')
 port.timeout=.5;end=time.monotonic()+240
 while time.monotonic()<end:
  b=port.read(512)
  if b:
   log.write(b);print(b.decode('ascii',errors='replace'),end='',flush=True)
log.close()
