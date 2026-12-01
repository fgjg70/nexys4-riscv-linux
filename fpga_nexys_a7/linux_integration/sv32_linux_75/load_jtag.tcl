open_hw
connect_hw_server
set targets [get_hw_targets -quiet]
if {[llength $targets] != 1 || ![string match *210292BD0087A* [lindex $targets 0]]} {error "Unexpected JTAG target"}
open_hw_target [lindex $targets 0]
set dev [lindex [get_hw_devices -quiet] 0]
refresh_hw_device $dev
set_property PROGRAM.FILE {C:/Users/chenq/Desktop/RISCV/FPGA-main/fpga_nexys_a7/linux_integration/sv32_linux_75/top_nexys4_ddr.bit} $dev
program_hw_devices $dev
puts "CUSTOM_CORE_JTAG_LOADED"
close_hw_target
close_hw
exit
