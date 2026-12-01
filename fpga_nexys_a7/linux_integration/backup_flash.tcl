set root [file normalize [file dirname [info script]]]
set backup [file join $root gesture75_build flash_backup_20261126.bin]
if {[file exists $backup]} {error "Backup already exists: $backup"}
open_hw
connect_hw_server
set targets [get_hw_targets -quiet]
if {[llength $targets] != 1 || ![string match *210292BD0087A* [lindex $targets 0]]} {error "Unexpected JTAG targets: $targets"}
open_hw_target [lindex $targets 0]
set devices [get_hw_devices -quiet]
if {[llength $devices] != 1 || [lindex $devices 0] ne "xc7a100t_0"} {error "Unexpected FPGA device: $devices"}
set dev [lindex $devices 0]
set parts [get_cfgmem_parts -quiet s25fl128sxxxxxx0-spi-x1_x2_x4]
if {[llength $parts] == 0} {error "Flash device description unavailable"}
create_hw_cfgmem -hw_device $dev [lindex $parts 0]
set cfg [get_property PROGRAM.HW_CFGMEM $dev]
create_hw_bitstream -hw_device $dev [get_property PROGRAM.HW_CFGMEM_BITFILE $dev]
program_hw_devices $dev
readback_hw_cfgmem -all -format bin -file $backup $cfg
if {![file exists $backup] || [file size $backup] != 16777216} {error "Flash backup has unexpected size"}
puts "FLASH_BACKUP_COMPLETE $backup [file size $backup]"
close_hw_target
close_hw
exit

