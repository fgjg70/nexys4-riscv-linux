# Persist a signed-off release without using the legacy gesture image.
if {$argc != 4} { error "Usage: persist_release_flash.tcl <backup|program|boot> <bitstream> <evidence_dir> <flash_part>" }
set action [lindex $argv 0]
set bitstream [file normalize [lindex $argv 1]]
set evidence [file normalize [lindex $argv 2]]
set part [lindex $argv 3]
if {$action ni {backup program boot}} { error "Unknown action" }
if {![file exists $bitstream]} { error "Missing release bitstream" }
file mkdir $evidence
set backup [file join $evidence flash_before.bin]
set image [file join $evidence release.mcs]
if {$action eq "backup" && [file exists $backup]} { error "Refusing to overwrite backup" }
if {$action eq "program" && (![file exists $backup] || [file size $backup] != 16777216)} { error "Full flash backup required" }
if {$action eq "program"} {
    write_cfgmem -force -format mcs -size 16 -interface SPIx4 -loadbit [list up 0x00000000 $bitstream] $image
}
open_hw
connect_hw_server
set targets [get_hw_targets -quiet]
if {[llength $targets] != 1 || ![string match *210292BD0087A* [lindex $targets 0]]} { error "Unexpected JTAG target: $targets" }
open_hw_target [lindex $targets 0]
set devices [get_hw_devices -quiet]
if {[llength $devices] != 1 || [lindex $devices 0] ne "xc7a100t_0"} { error "Unexpected FPGA: $devices" }
set dev [lindex $devices 0]
if {$action eq "boot"} {
    boot_hw_device $dev
    refresh_hw_device $dev
    puts "FLASH_BOOT_REQUESTED"
    puts "FPGA_STATUS [get_property REGISTER.CONFIG_STATUS $dev]"
} else {
    set parts [lsort -unique [get_cfgmem_parts -quiet $part]]
    if {[llength $parts] != 1} { error "Expected one flash part: $parts" }
    create_hw_cfgmem -hw_device $dev [lindex $parts 0]
    set cfg [get_property PROGRAM.HW_CFGMEM $dev]
    create_hw_bitstream -hw_device $dev [get_property PROGRAM.HW_CFGMEM_BITFILE $dev]
    program_hw_devices $dev
    if {$action eq "backup"} {
        readback_hw_cfgmem -all -format bin -file $backup $cfg
        if {![file exists $backup] || [file size $backup] != 16777216} { error "Backup size invalid" }
        puts "FULL_FLASH_BACKUP_COMPLETE $backup"
    } else {
        set_property PROGRAM.ADDRESS_RANGE use_file $cfg
        set_property PROGRAM.FILES [list $image] $cfg
        set_property PROGRAM.ERASE 1 $cfg
        set_property PROGRAM.BLANK_CHECK 0 $cfg
        set_property PROGRAM.CFG_PROGRAM 1 $cfg
        set_property PROGRAM.VERIFY 1 $cfg
        program_hw_cfgmem $cfg
        puts "FLASH_PROGRAM_AND_VERIFY_COMPLETE"
        readback_hw_cfgmem -all -format bin -file [file join $evidence flash_after.bin] $cfg
        puts "FULL_FLASH_READBACK_COMPLETE"
    }
}
close_hw_target
close_hw
exit 0
