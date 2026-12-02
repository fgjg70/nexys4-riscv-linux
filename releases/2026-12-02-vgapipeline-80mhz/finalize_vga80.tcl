if {$argc != 2} { error "Usage: finalize_vga80.tcl <checkpoint> <output_directory>" }
set checkpoint [file normalize [lindex $argv 0]]
set output_dir [file normalize [lindex $argv 1]]
file mkdir [file join $output_dir reports]
open_checkpoint $checkpoint
set mmcm [get_cells u_clk_wiz/inst/mmcm_adv_inst]
if {[llength $mmcm] != 1} { error "Expected one board MMCM" }
set original [list [get_property CLKFBOUT_MULT_F $mmcm] [get_property DIVCLK_DIVIDE $mmcm] [get_property CLKOUT0_DIVIDE_F $mmcm] [get_property CLKOUT1_DIVIDE $mmcm] [get_property CLKOUT2_DIVIDE $mmcm] [get_property CLKOUT3_DIVIDE $mmcm]]
if {$original ne {11.250 1 5.625 45 47 14} && $original ne {12.000 1 6.000 48 50 15}} {
    error "Unexpected MMCM settings: $original"
}
set clock_names {}
foreach output_index {0 1 2 3} {
    set clocks [get_clocks -of_objects [get_pins u_clk_wiz/inst/mmcm_adv_inst/CLKOUT$output_index]]
    if {[llength $clocks] != 1} { error "Expected one clock for MMCM output $output_index" }
    lappend clock_names [get_property NAME $clocks]
}
set_property -dict {CLKFBOUT_MULT_F 12.000 DIVCLK_DIVIDE 1 CLKOUT0_DIVIDE_F 6.000 CLKOUT1_DIVIDE 48 CLKOUT2_DIVIDE 50 CLKOUT3_DIVIDE 15} $mmcm
foreach output_index {0 1 2 3} multiplier {2 1 6 4} divider {1 4 25 5} expected_period {5.0 40.0 41.666667 12.5} {
    set name [lindex $clock_names $output_index]
    create_generated_clock -name $name -source [get_pins u_clk_wiz/inst/mmcm_adv_inst/CLKIN1] -multiply_by $multiplier -divide_by $divider [get_pins u_clk_wiz/inst/mmcm_adv_inst/CLKOUT$output_index]
    if {abs([get_property PERIOD [get_clocks $name]] - $expected_period) > 0.001} { error "Incorrect actual frequency: $name" }
}
set_clock_groups -asynchronous \
    -group [get_clocks -of_objects [get_nets {clk_100m clk_200m clk_24m}]] \
    -group [get_clocks -of_objects [get_nets clk_25m]] \
    -group [get_clocks -of_objects [get_nets ui_clk]] \
    -group [get_clocks cam_pclk_pin]
report_clocks -file [file join $output_dir reports clocks.rpt]
report_timing_summary -delay_type min_max -report_unconstrained -file [file join $output_dir reports timing_impl.rpt]
report_utilization -file [file join $output_dir reports util_impl.rpt]
report_drc -file [file join $output_dir reports drc_impl.rpt]
report_cdc -file [file join $output_dir reports cdc_impl.rpt]
set setup [get_timing_paths -quiet -delay_type max -max_paths 1]
set hold [get_timing_paths -quiet -delay_type min -max_paths 1]
if {![llength $setup] || ![llength $hold]} { error "Missing timing paths" }
set setup_slack [get_property SLACK [lindex $setup 0]]
set hold_slack [get_property SLACK [lindex $hold 0]]
set drc_errors [llength [get_drc_violations -quiet -filter {SEVERITY == Error}]]
if {$setup_slack < 0 || $hold_slack < 0 || $drc_errors != 0} { error "Exact 80 MHz timing/DRC failed: setup=$setup_slack hold=$hold_slack DRC=$drc_errors" }
write_checkpoint -force [file join $output_dir routed.dcp]
write_bitstream -force [file join $output_dir top_nexys4_ddr.bit]
write_cfgmem -force -format BIN -interface SPIx4 -size 16 -loadbit "up 0x00000000 [file join $output_dir top_nexys4_ddr.bit]" [file join $output_dir top_nexys4_ddr.bin]
set report [open [file join $output_dir signoff.json] w]
puts $report "{\"passed\": true, \"setup_slack_ns\": $setup_slack, \"hold_slack_ns\": $hold_slack, \"drc_errors\": $drc_errors}"
close $report
puts "VGA_PIPELINE_80MHZ_SIGNOFF_PASSED setup=$setup_slack hold=$hold_slack"
close_design
exit 0
