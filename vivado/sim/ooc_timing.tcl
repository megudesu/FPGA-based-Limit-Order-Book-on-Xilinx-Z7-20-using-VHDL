# Out-of-context synth + place + route of OrderBookDDR and LatencyRecorder alone at
# 9.000 ns (111.111 MHz) on the Zybo Z7-20 part, to check timing without rebuilding
# the whole block design. Non-project mode: does not touch the Vivado project.
#   vivado -mode batch -source ooc_timing.tcl
set src [file join [file dirname [file normalize [info script]]] .. {Trading System.srcs} sources_1 new]
set out [file join [file dirname [file normalize [info script]]] ooc_timing]
file mkdir $out
set part xc7z020clg400-1
set summary [open [file join $out summary.txt] w]
foreach {top clk generics} [list OrderBookDDR clk {ORDER_CAPACITY=16384} LatencyRecorder s_axi_aclk {}] {
    read_vhdl [list [file join $src $top.vhd]]
    set g {}
    foreach kv $generics { lappend g -generic $kv }
    synth_design -top $top -part $part -mode out_of_context {*}$g
    create_clock -period 9.000 -name clk [get_ports $clk]
    opt_design
    place_design
    phys_opt_design
    route_design
    report_timing_summary -max_paths 10 -file [file join $out timing_$top.rpt]
    report_utilization -file [file join $out util_$top.rpt]
    set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
    set whs [get_property SLACK [get_timing_paths -max_paths 1 -hold]]
    puts $summary "$top: WNS=$wns ns WHS=$whs ns"
    flush $summary
    close_design
}
close $summary
puts [read [open [file join $out summary.txt]]]

