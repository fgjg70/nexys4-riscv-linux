# Rebuild the unmodified RVComp Nexys hardware with the installed Vivado.
set base [file normalize [file join [file dirname [info script]] RVComp-1.1.2]]
set output [file normalize [file join [file dirname [info script]] gesture75_build]]
file mkdir $output
create_project -force rvcomp_baseline [file join $output project] -part xc7a100tcsg324-1
set_property target_language Verilog [current_project]
set_property include_dirs [list [file join $base src]] [current_fileset]
set sources [list [file join $base bootrom bootrom.v]]
foreach folder {src src/soc src/cpu src/mmu src/cache src/clint src/plic src/uart src/dram src/sdcram src/ether} {
  set sources [concat $sources [glob -nocomplain [file join $base $folder *.v]]]
}
set sources [lsearch -all -inline -not -exact $sources [file join $base src soc soc.v]]
set sources [lsearch -all -inline -not -exact $sources [file join $base src soc axi_interconnect.v]]
add_files -norecurse $sources
set extra [file join [file dirname [info script]] rtl]
add_files -norecurse [list [file join $extra soc_gpu_gesture.v] [file join $extra axi_interconnect_gesture.v] [file join $extra rvcomp_gpu_gesture.v] [file join $extra uart_with_keyboard.v] [file join $extra ps2_text_debug.v] [file join $extra ps2_text_input.v] [file join $extra gesture_engine.v] [file join $extra gesture_classify.v] [file join [file dirname [info script]] .. rtl nexys_ps2_keyboard.v]]
add_files -norecurse [file join [file dirname [info script]] bootrom75 bootrom.mem]
set_property file_type {Memory Initialization Files} [get_files bootrom.mem]
set vision [file join [file dirname [info script]] .. build vision_models rtl]
add_files -norecurse [list [file join [file dirname [info script]] .. rtl nexys_ov5640.v] [file join $vision camera_sccb.v] [file join $vision camera_dvp_capture.v] [file join $vision vision_framebuffer.v]]
add_files -norecurse [list [file join $vision vision_npu.v] [file join $vision nn_conv_engine.v] [file join $vision vision_snapshot.v] [file join $vision vision_video_bridge.v]]
set_property top soc_gpu_gesture [current_fileset]
set_property verilog_define {CLK_FREQ_MHZ=75} [current_fileset]
add_files -fileset constrs_1 [file join [file dirname [info script]] rtl gpu_camera.xdc]
create_ip -name mig_7series -vendor xilinx.com -library ip -version 4.2 -module_name mig_7series_0
set_property CONFIG.XML_INPUT_FILE [file join $base fpga Xilinx nexys4ddr mig.prj] [get_ips mig_7series_0]
create_ip -name clk_wiz -vendor xilinx.com -library ip -version 6.0 -module_name clk_wiz_0
set_property -dict [list CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {166.66667} CONFIG.CLKOUT2_REQUESTED_OUT_FREQ {200.00000} CONFIG.CLKOUT2_USED {true} CONFIG.NUM_OUT_CLKS {2}] [get_ips clk_wiz_0]
create_ip -name clk_wiz -vendor xilinx.com -library ip -version 6.0 -module_name clk_wiz_1
set_property -dict [list CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {75.00000} CONFIG.PRIM_IN_FREQ {100.00000}] [get_ips clk_wiz_1]
create_ip -name clk_wiz -vendor xilinx.com -library ip -version 6.0 -module_name clk_wiz_2
set_property -dict [list CONFIG.NUM_OUT_CLKS {2} CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {50.000000} CONFIG.CLKOUT2_REQUESTED_OUT_FREQ {50.000000} CONFIG.CLKOUT2_REQUESTED_PHASE {-45.000} CONFIG.CLKOUT2_USED {true} CONFIG.PRIM_IN_FREQ {100.00000}] [get_ips clk_wiz_2]
create_ip -name clk_wiz -vendor xilinx.com -library ip -version 6.0 -module_name clk_wiz_vga
set_property -dict [list CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {25.00000} CONFIG.PRIM_IN_FREQ {100.00000}] [get_ips clk_wiz_vga]
generate_target all [get_ips]
update_compile_order -fileset sources_1
launch_runs synth_1 -jobs 4
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {error "Baseline synthesis failed"}
open_run synth_1
report_utilization -file [file join $output utilization.rpt]
puts "RVCOMP_BASELINE_SYNTHESIS_COMPLETED"
close_project
exit
