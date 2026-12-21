set root [file normalize [file join [file dirname [info script]] ..]]
open_project [file join $root vivado {Trading System.xpr}]
set tb [file join $root vivado sim tb_orderbook_replay.vhd]
if {[llength [get_files -quiet $tb]] == 0} {
    add_files -fileset sim_1 -norecurse $tb
}
set_property file_type {VHDL 2008} [get_files $tb]
set_property top tb_orderbook_replay [get_filesets sim_1]
set_property top_auto_set 0 [get_filesets sim_1]
set input [file join $root vivado testdata message_preprocessed.bin]
set_property generic "G_INPUT_FILE=$input" [get_filesets sim_1]
update_compile_order -fileset sim_1
launch_simulation -simset sim_1 -mode behavioral
run all
close_sim
close_project
