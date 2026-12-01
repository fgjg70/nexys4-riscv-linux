import serial, time, subprocess
from pathlib import Path
base=Path(r'C:\Users\chenq\Desktop\RISCV\FPGA-main\fpga_nexys_a7\linux_integration\sv32_linux_75')
with serial.Serial('COM20',115200,timeout=0.5) as port, (base/'boot_capture.log').open('wb',buffering=0) as out:
    proc=subprocess.Popen([r'E:\Vivado\2018.3\bin\vivado.bat','-mode','batch','-source',str(base/'load_jtag.tcl')],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    end=time.monotonic()+50
    while time.monotonic()<end:
        data=port.read(256)
        if data:
            out.write(data)
            print(data.decode('ascii',errors='replace'),end='',flush=True)
    print('\nPROGRAM RESULT',proc.poll(),flush=True)
