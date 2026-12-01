import sys,subprocess
from pathlib import Path
base=Path(r'C:\Users\chenq\Desktop\RISCV\FPGA-main\fpga_nexys_a7\linux_integration')
repo=base/'nexys4-riscv-linux';out=base/'sv32_linux_75'
sys.path.insert(0,str(repo/'tools'));import verify
viv=Path(r'E:\Vivado\2018.3\bin')
cmds=[[str(viv/'xvlog.bat'),'--nolog','-i',str(repo/'rtl/cpu')]+[str(repo/x) for x in verify.LINUX_SOC_RTL]+[str(repo/'sim/tb_linux_soc.v')],[str(viv/'xelab.bat'),'--nolog','-mt','off','-debug','off','tb_linux_soc','-s','mmu_transition'],[str(viv/'xsim.bat'),'mmu_transition','--nolog','-R','-testplusarg',f'ram={repo.as_posix()}/sim/prog/linux_mmu_transition.hex','-testplusarg','max_cycles=300000']]
for cmd in cmds:
 print('RUN',cmd[0],flush=True);p=subprocess.run(cmd,cwd=out)
 if p.returncode:sys.exit(p.returncode)
