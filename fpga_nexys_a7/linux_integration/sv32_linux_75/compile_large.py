import sys,subprocess
from pathlib import Path
base=Path(r'C:\Users\chenq\Desktop\RISCV\FPGA-main\fpga_nexys_a7\linux_integration');repo=base/'nexys4-riscv-linux';out=base/'sv32_linux_75'
sys.path.insert(0,str(repo/'tools'));import verify
viv=Path(r'E:\Vivado\2018.3\bin')
for cmd in [[str(viv/'xvlog.bat'),'--nolog','-i',str(repo/'rtl/cpu')]+[str(repo/x) for x in verify.LINUX_SOC_RTL]+[str(out/'tb_large_ram.v')],[str(viv/'xelab.bat'),'--nolog','-mt','off','-debug','off','tb_linux_soc','-s','large_ram']]:
 r=verify.run_cmd(cmd,out);print(r.stdout[-900:]);
 if r.returncode:sys.exit(r.returncode)
