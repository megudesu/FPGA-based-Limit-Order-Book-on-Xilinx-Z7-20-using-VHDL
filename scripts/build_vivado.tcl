set root [file normalize [file join [file dirname [info script]] ..]]
set project [file join $root vivado {Trading System.xpr}]
open_project $project
set bd [get_files -quiet */BRAM.bd]
if {[llength $bd] != 1} {error "Expected one BRAM block design"}
generate_target all $bd
set_property source_mgmt_mode All [current_project]
set wrapper [make_wrapper -files $bd -top]
add_files -norecurse [list $wrapper]
set_property top_auto_set 0 [get_filesets sources_1]
set_property top BRAM_wrapper [get_filesets sources_1]
update_compile_order -fileset sources_1
reset_run synth_1
launch_runs synth_1 -jobs 4
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {error "Synthesis failed"}
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {error "Implementation failed"}
open_run impl_1
file mkdir [file join $root hardware]
write_hw_platform -fixed -include_bit -force [file join $root hardware TradingSystem.xsa]
close_project




