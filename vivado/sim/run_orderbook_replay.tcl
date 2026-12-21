# Launch the simulation-only replay through the real stream adapter, parser,
# and OrderBookDDR. Edit G_MAX_EVENTS in the testbench to change the prefix.
set sim_dir [file dirname [file normalize [info script]]]
set project_root [file dirname $sim_dir]
set project_file [file join $project_root "Trading System.xpr"]
set tb_file [file join $sim_dir "tb_orderbook_replay.vhd"]
set xsim_dir [file join $project_root "Trading System.sim" "sim_1" "behav" "xsim"]
set wave_file [file join $xsim_dir "orderbook_replay.wcfg"]

open_project -quiet $project_file

set tb_file_obj [get_files -quiet [list $tb_file]]
if {[llength $tb_file_obj] == 0} {
    add_files -fileset sim_1 -norecurse [list $tb_file]
    set tb_file_obj [get_files -quiet [list $tb_file]]
}
set_property file_type {VHDL 2008} $tb_file_obj
set_property used_in_synthesis false $tb_file_obj
set simset [get_filesets sim_1]
set_property top tb_orderbook_replay $simset
set_property top_auto_set 0 $simset
update_compile_order -fileset sim_1

launch_simulation -simset sim_1 -mode behavioral

# Record only the observable pipeline and avoid dumping the large BRAM arrays.
log_wave /tb_orderbook_replay/clk
log_wave /tb_orderbook_replay/rst
log_wave /tb_orderbook_replay/sim_event_index
log_wave /tb_orderbook_replay/sim_event_word
log_wave /tb_orderbook_replay/mm2s_tdata
log_wave /tb_orderbook_replay/mm2s_tvalid
log_wave /tb_orderbook_replay/mm2s_tready
log_wave /tb_orderbook_replay/parser_event_valid
log_wave /tb_orderbook_replay/parser_input_ready
log_wave /tb_orderbook_replay/parsed_valid
log_wave /tb_orderbook_replay/parsed_ready
log_wave /tb_orderbook_replay/parsed_type
log_wave /tb_orderbook_replay/parsed_side
log_wave /tb_orderbook_replay/parsed_order_id
log_wave /tb_orderbook_replay/parsed_quantity
log_wave /tb_orderbook_replay/parsed_price
log_wave /tb_orderbook_replay/book_valid
log_wave /tb_orderbook_replay/book_ready
log_wave /tb_orderbook_replay/update_done
log_wave /tb_orderbook_replay/event_error
log_wave /tb_orderbook_replay/sim_event_error_seen
log_wave /tb_orderbook_replay/best_bid
log_wave /tb_orderbook_replay/best_bid_size
log_wave /tb_orderbook_replay/best_ask
log_wave /tb_orderbook_replay/best_ask_size
log_wave /tb_orderbook_replay/sim_latency_cycles
log_wave /tb_orderbook_replay/sim_completed_events
set_property radix unsigned [get_objects /tb_orderbook_replay/sim_event_index]
set_property radix unsigned [get_objects /tb_orderbook_replay/sim_latency_cycles]
set_property radix unsigned [get_objects /tb_orderbook_replay/sim_completed_events]
set_property radix unsigned [get_objects /tb_orderbook_replay/parsed_order_id]
set_property radix unsigned [get_objects /tb_orderbook_replay/parsed_quantity]
set_property radix unsigned [get_objects /tb_orderbook_replay/parsed_price]
set_property radix unsigned [get_objects /tb_orderbook_replay/best_bid]
set_property radix unsigned [get_objects /tb_orderbook_replay/best_bid_size]
set_property radix unsigned [get_objects /tb_orderbook_replay/best_ask]
set_property radix unsigned [get_objects /tb_orderbook_replay/best_ask_size]

run all
catch {wave zoom -fit}
save_wave_config $wave_file
close_sim
close_project
puts "Simulation waveform saved to $wave_file"
