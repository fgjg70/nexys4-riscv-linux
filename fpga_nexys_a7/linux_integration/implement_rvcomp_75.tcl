set root [file normalize [file dirname [info script]]]
set out [file join $root baseline75_build]
open_project [file join $out project rvcomp_baseline.xpr]
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
set status [get_property STATUS [get_runs impl_1]]
puts "BASELINE_IMPLEMENTATION_STATUS $status"
if {[get_property PROGRESS [get_runs impl_1]] ne "100%" || ![string match "*Complete*" $status]} { error "Baseline implementation failed" }
open_run impl_1
report_timing_summary -delay_type min_max -report_unconstrained -file [file join $out timing.rpt]
report_drc -file [file join $out drc.rpt]
foreach delay_type {max min} {
 set paths [get_timing_paths -quiet -delay_type $delay_type -max_paths 1]
 if {![llength $paths] || [get_property SLACK $paths] < 0} { error "Baseline timing failed: $delay_type" }
}
if {[llength [get_drc_violations -quiet -filter {SEVERITY == Error}]]} {error "Baseline DRC failed"}
puts "RVCOMP_BASELINE_IMPLEMENTATION_PASSED"
close_project
exit
