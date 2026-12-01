set root [file normalize [file dirname [info script]]]
set bit [file join $root gesture75_build project rvcomp_baseline.runs impl_1 soc_gpu_gesture.bit]
set out [file join $root gesture75_build rvcomp_boot.mcs]
write_cfgmem -force -format mcs -size 16 -interface SPIx1 -loadbit "up 0x00000000 $bit" $out
puts "CFGMEM_IMAGE_READY $out"
exit
