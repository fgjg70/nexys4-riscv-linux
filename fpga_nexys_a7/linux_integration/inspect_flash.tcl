open_hw
connect_hw_server
set targets [get_hw_targets -quiet]
if {[llength $targets] != 1 || ![string match *210292BD0087A* [lindex $targets 0]]} {error "Unexpected JTAG target"}
open_hw_target [lindex $targets 0]
set dev [lindex [get_hw_devices -quiet] 0]
refresh_hw_device $dev
report_property $dev
puts "FLASH_PARTS [get_cfgmem_parts *n25q128*]"
puts "FLASH_PARTS_SPANSION [get_cfgmem_parts *s25fl128*]"
puts "HELP_PROG [help program_hw_cfgmem]"
puts "HELP_REFRESH [help refresh_hw_cfgmem]"
close_hw_target
close_hw
exit
