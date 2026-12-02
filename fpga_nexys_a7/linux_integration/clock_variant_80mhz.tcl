if {$argc != 2} { error "Usage: clock_variant_80mhz.tcl <source_checkpoint> <output_directory>" }
set checkpoint [file normalize [lindex $argv 0]]
set output_dir [file normalize [lindex $argv 1]]
file mkdir [file join $output_dir reports]
open_checkpoint $checkpoint
set mmcm [get_cells u_clk_wiz/inst/mmcm_adv_inst]
if {[llength $mmcm] != 1} { error "Expected exactly one board MMCM" }
if {[get_property CLKFBOUT_MULT_F $mmcm] != 6 || [get_property DIVCLK_DIVIDE $mmcm] != 1 || [get_property CLKOUT0_DIVIDE_F $mmcm] != 3 || [get_property CLKOUT1_DIVIDE $mmcm] != 24 || [get_property CLKOUT2_DIVIDE $mmcm] != 25 || [get_property CLKOUT3_DIVIDE $mmcm] != 6} {
  error "Unexpected board clock configuration"
}
set cpu_pin [get_pins u_clk_wiz/inst/mmcm_adv_inst/CLKOUT3]
set cpu_clock [get_clocks -of_objects $cpu_pin]
if {[llength $cpu_clock] != 1} { error "Missing CPU clock" }
set clock_name [get_property NAME $cpu_clock]
set_property -dict {CLKFBOUT_MULT_F 12.000 CLKOUT0_DIVIDE_F 6.000 CLKOUT1_DIVIDE 48 CLKOUT2_DIVIDE 50 CLKOUT3_DIVIDE 15} $mmcm
create_generated_clock -name $clock_name -source [get_pins u_clk_wiz/inst/mmcm_adv_inst/CLKIN1] -multiply_by 4 -divide_by 5 $cpu_pin
set_clock_groups -asynchronous \
  -group [get_clocks -of_objects [get_nets {clk_100m clk_200m clk_24m}]] \
  -group [get_clocks -of_objects [get_nets clk_25m]] \
  -group [get_clocks -of_objects [get_nets ui_clk]] \
  -group [get_clocks cam_pclk_pin]
if {abs([get_property PERIOD [get_clocks $clock_name]] - 12.5) > 0.001} { error "CPU clock is not 80 MHz" }
report_clocks -file [file join $output_dir reports clocks.rpt]
report_timing_summary -delay_type min_max -report_unconstrained -file [file join $output_dir reports timing_impl.rpt]
report_utilization -file [file join $output_dir reports util_impl.rpt]
report_drc -file [file join $output_dir reports drc_impl.rpt]
set setup_slack [get_property SLACK [lindex [get_timing_paths -delay_type max -max_paths 1] 0]]
set hold_slack [get_property SLACK [lindex [get_timing_paths -delay_type min -max_paths 1] 0]]
set drc_errors [llength [get_drc_violations -quiet -filter {SEVERITY == Error}]]
if {$setup_slack < 0 || $hold_slack < 0 || $drc_errors != 0} { error "80 MHz signoff failed" }
write_checkpoint -force [file join $output_dir routed.dcp]
write_bitstream -force [file join $output_dir top_nexys4_ddr.bit]
write_cfgmem -force -format BIN -interface SPIx4 -size 16 -loadbit "up 0x00000000 [file join $output_dir top_nexys4_ddr.bit]" [file join $output_dir top_nexys4_ddr.bin]
set report [open [file join $output_dir signoff.json] w]
puts $report "{\"passed\": true, \"setup_slack_ns\": $setup_slack, \"hold_slack_ns\": $hold_slack, \"drc_errors\": $drc_errors}"
close $report
puts "CLOCK_VARIANT_80MHZ_PASSED setup=$setup_slack hold=$hold_slack"
close_design
exit 0
