set root [file normalize [file dirname [info script]]]
set backup [file join $root gesture75_build flash_backup_20261126.bin]
set image [file join $root gesture75_build rvcomp_boot.mcs]
if {![file exists $backup] || [file size $backup] != 16777216 || ![file exists $image]} {error "Required backup or image missing"}
open_hw
connect_hw_server
set targets [get_hw_targets -quiet]
if {[llength $targets] != 1 || ![string match *210292BD0087A* [lindex $targets 0]]} {error "Unexpected JTAG target"}
open_hw_target [lindex $targets 0]
set devices [get_hw_devices -quiet]
if {[llength $devices] != 1 || [lindex $devices 0] ne "xc7a100t_0"} {error "Unexpected FPGA device"}
set dev [lindex $devices 0]
set parts [get_cfgmem_parts -quiet s25fl128sxxxxxx0-spi-x1_x2_x4]
if {![llength $parts]} {error "Flash device description unavailable"}
create_hw_cfgmem -hw_device $dev [lindex $parts 0]
set cfg [get_property PROGRAM.HW_CFGMEM $dev]
set_property PROGRAM.ADDRESS_RANGE use_file $cfg
set_property PROGRAM.FILES [list $image] $cfg
set_property PROGRAM.ERASE 1 $cfg
set_property PROGRAM.BLANK_CHECK 0 $cfg
set_property PROGRAM.CFG_PROGRAM 1 $cfg
set_property PROGRAM.VERIFY 1 $cfg
create_hw_bitstream -hw_device $dev [get_property PROGRAM.HW_CFGMEM_BITFILE $dev]
program_hw_devices $dev
program_hw_cfgmem $cfg
puts "FLASH_PROGRAM_AND_VERIFY_COMPLETE"
close_hw_target
close_hw
exit
