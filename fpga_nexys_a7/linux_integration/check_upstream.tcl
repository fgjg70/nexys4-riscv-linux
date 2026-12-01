if {$argc != 1} { error "Usage: check_upstream.tcl <build_directory>" }
set output_dir [file normalize [lindex $argv 0]]
open_checkpoint [file join $output_dir routed.dcp]
set setup_paths [get_timing_paths -quiet -delay_type max -max_paths 1]
set hold_paths [get_timing_paths -quiet -delay_type min -max_paths 1]
if {![llength $setup_paths] || ![llength $hold_paths]} { error "Missing timing paths" }
set setup_slack [get_property SLACK [lindex $setup_paths 0]]
set hold_slack [get_property SLACK [lindex $hold_paths 0]]
report_timing_summary -delay_type min_max -report_unconstrained -file [file join $output_dir reports timing_signoff.rpt]
report_drc -file [file join $output_dir reports drc_signoff.rpt]
set drc_errors [llength [get_drc_violations -quiet -filter {SEVERITY == Error}]]
set passed [expr {$setup_slack >= 0 && $hold_slack >= 0 && $drc_errors == 0}]
set passed_json [expr {$passed ? "true" : "false"}]
set report [open [file join $output_dir signoff.json] w]
puts $report "{\"passed\": $passed_json, \"setup_slack_ns\": $setup_slack, \"hold_slack_ns\": $hold_slack, \"drc_errors\": $drc_errors}"
close $report
if {!$passed} { error "Timing/DRC failed: setup=$setup_slack hold=$hold_slack errors=$drc_errors" }
puts "UPSTREAM_SIGNOFF_PASSED setup=$setup_slack hold=$hold_slack"
close_design
exit 0
