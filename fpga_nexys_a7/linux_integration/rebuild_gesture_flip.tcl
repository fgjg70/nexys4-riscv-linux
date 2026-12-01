set root [file normalize [file dirname [info script]]]
set out [file join $root gesture75_build]
open_project [file join $out project rvcomp_baseline.xpr]
add_files -norecurse [file join $root rtl ps2_text_input.v]
update_compile_order -fileset sources_1
reset_run synth_1
launch_runs synth_1 -jobs 4
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%" || ![string match "*Complete*" [get_property STATUS [get_runs synth_1]]]} { error "Synthesis failed" }
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%" || ![string match "*Complete*" [get_property STATUS [get_runs impl_1]]]} { error "Implementation failed" }
open_run impl_1
report_timing_summary -delay_type min_max -report_unconstrained -file [file join $out timing_flipped.rpt]
report_drc -file [file join $out drc_flipped.rpt]
foreach delay_type {max min} {
 set paths [get_timing_paths -quiet -delay_type $delay_type -max_paths 1]
 if {![llength $paths] || [get_property SLACK $paths] < 0} { error "Timing failed: $delay_type" }
}
if {[llength [get_drc_violations -quiet -filter {SEVERITY == Error}]]} {error "DRC failed"}
puts "FLIPPED_IMPLEMENTATION_PASSED"
close_project
exit
