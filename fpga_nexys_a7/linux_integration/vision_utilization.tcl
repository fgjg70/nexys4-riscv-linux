set root [file normalize [file join [file dirname [info script]] ..]]
open_checkpoint [file join $root build vision_models routed.dcp]
report_utilization -hierarchical -hierarchical_depth 4 -file [file join $root linux_integration vision_hierarchy.rpt]
close_design
exit
