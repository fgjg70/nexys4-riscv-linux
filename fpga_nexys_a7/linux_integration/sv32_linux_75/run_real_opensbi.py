import sys,subprocess
from pathlib import Path
base=Path(r'C:\Users\chenq\Desktop\RISCV\FPGA-main\fpga_nexys_a7\linux_integration')
repo=base/'nexys4-riscv-linux';out=base/'sv32_linux_75'
sys.path.insert(0,str(repo/'tools'));import verify
viv=Path(r'E:\Vivado\2018.3\bin')
cmds=[[str(viv/'xvlog.bat'),'--nolog','-i',str(repo/'rtl/cpu')]+[str(repo/x) for x in verify.LINUX_SOC_RTL]+[str(out/'tb_real_opensbi.v')],[str(viv/'xelab.bat'),'--nolog','-mt','off','-debug','off','tb_real_opensbi','-s','real_opensbi'],[str(viv/'xsim.bat'),'real_opensbi','--nolog','-R']]
for cmd in cmds:
 print('RUN',cmd[0],flush=True)
 p=subprocess.run(cmd,cwd=out)
 if p.returncode:sys.exit(p.returncode)
