if {$argc != 1} { error "Usage: program_upstream_jtag.tcl <bitstream>" }
set bitstream [file normalize [lindex $argv 0]]
if {![file exists $bitstream] || [file size $bitstream] == 0} { error "Missing bitstream" }
open_hw
connect_hw_server
set targets [get_hw_targets -quiet]
if {[llength $targets] != 1 || ![string match *210292BD0087A* [lindex $targets 0]]} { error "Unexpected JTAG target: $targets" }
open_hw_target [lindex $targets 0]
set devices [get_hw_devices -quiet]
if {[llength $devices] != 1 || [lindex $devices 0] ne "xc7a100t_0"} { error "Unexpected FPGA: $devices" }
set device [lindex $devices 0]
refresh_hw_device $device
set_property PROGRAM.FILE $bitstream $device
program_hw_devices $device
refresh_hw_device $device
puts "UPSTREAM_JTAG_PROGRAMMED $bitstream"
puts "FPGA_STATUS [get_property REGISTER.CONFIG_STATUS $device]"
close_hw_target
close_hw
exit 0
