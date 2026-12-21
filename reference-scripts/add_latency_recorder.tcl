# add_latency_recorder.tcl
# 1. Refreshes OrderBook_0 (bitmap best-price version of OrderBookDDR.vhd; dbg_path is now 22 bits).
# 2. Adds LatencyRecorder as latency_rec_0 on a new SmartConnect master at 0x43C0_0000 (512K),
#    fed by OrderBook_0 update_done / dbg_latency / dbg_event_start.
# 3. Optionally rebuilds the bitstream, copies it to the Vitis loader and exports the XSA.
#
# GUI   : with the project open, Tcl console:
#           source {D:/FPGAProjects/Vivado/Trading System/scripts/add_latency_recorder.tcl}
# Batch : (close the project in the GUI first)
#           vivado -mode batch -source add_latency_recorder.tcl -tclargs <build 0|1> <remove_ila 0|1>
#
# Options (-tclargs, or set the variables before sourcing):
#   LATREC_BUILD       1 = synth/impl/bitstream/export (default), 0 = only edit the block design
#   LATREC_REMOVE_ILA  1 = delete lob_ila (frees ~30 BRAM36 and eases timing), 0 = keep it (default)

if {[info exists argv] && [llength $argv] >= 1} { set LATREC_BUILD [lindex $argv 0] }
if {[info exists argv] && [llength $argv] >= 2} { set LATREC_REMOVE_ILA [lindex $argv 1] }
if {![info exists LATREC_BUILD]} { set LATREC_BUILD 1 }
if {![info exists LATREC_REMOVE_ILA]} { set LATREC_REMOVE_ILA 0 }

set script_dir [file dirname [file normalize [info script]]]
set proj_root  [file dirname $script_dir]
set xpr        [file join $proj_root "Trading System.xpr"]
set out_dir    [file join $proj_root export latrec_build]
file mkdir $out_dir

if {[catch {current_project}]} { open_project $xpr }

set rec_file [file join $proj_root "Trading System.srcs" sources_1 new LatencyRecorder.vhd]
# Paths contain a space ("Trading System"): Vivado file-list arguments must be wrapped in [list ...].
if {[llength [get_files -quiet [list $rec_file]]] == 0} {
    add_files -fileset sources_1 -norecurse [list $rec_file]
}
update_compile_order -fileset sources_1
open_bd_design [get_files BRAM.bd]

# ---------------------------------------------------------------------------
# 1. Refresh OrderBook_0 (bitmap version, 22-bit dbg_path)
# ---------------------------------------------------------------------------
# Always refresh: the module must pick up the current OrderBookDDR.vhd.
puts "LATREC: refreshing OrderBook_0 module reference"
if {[catch {update_module_reference [get_ips -quiet BRAM_OrderBook_0_*]} msg]} {
    if {[catch {update_module_reference [get_bd_cells OrderBook_0]} msg2]} {
        error "LATREC: could not refresh OrderBook_0 ($msg2). Right-click OrderBook_0 -> Refresh Module, then source this script again."
    }
}

# ---------------------------------------------------------------------------
# 2. ILA: remove it, or widen the dbg_path probe to match
# ---------------------------------------------------------------------------
if {[llength [get_bd_cells -quiet lob_ila]]} {
    if {$LATREC_REMOVE_ILA} {
        puts "LATREC: removing lob_ila"
        set ila_nets {}
        foreach pin [get_bd_pins -quiet lob_ila/probe*] {
            foreach n [get_bd_nets -quiet -of_objects $pin] {
                # Only delete nets that exist just for the ILA (2 pins: source + ILA probe).
                if {[llength [get_bd_pins -quiet -of_objects $n]] <= 2} { lappend ila_nets $n }
            }
        }
        delete_bd_objs -quiet [concat $ila_nets [get_bd_cells lob_ila]]
    } else {
        set_property CONFIG.C_PROBE22_WIDTH 22 [get_bd_cells lob_ila]
        puts "LATREC: lob_ila probe22 (dbg_path) widened to 22 bits"
    }
}

# ---------------------------------------------------------------------------
# 3. latency_rec_0
# ---------------------------------------------------------------------------
proc latrec_connect {src dst} {
    set src_pin [get_bd_pins $src]
    set dst_pin [get_bd_pins $dst]
    if {[llength [get_bd_nets -quiet -of_objects $dst_pin]]} { return }
    set existing [get_bd_nets -quiet -of_objects $src_pin]
    if {[llength $existing]} {
        connect_bd_net -net $existing $dst_pin
    } else {
        connect_bd_net $src_pin $dst_pin
    }
}

if {[llength [get_bd_cells -quiet latency_rec_0]] == 0} {
    create_bd_cell -type module -reference LatencyRecorder latency_rec_0

    set smc [get_bd_cells axi_smc]
    set n_mi [get_property CONFIG.NUM_MI $smc]
    set_property CONFIG.NUM_MI [expr {$n_mi + 1}] $smc
    set mi [format "M%02d_AXI" $n_mi]
    connect_bd_intf_net [get_bd_intf_pins axi_smc/$mi] [get_bd_intf_pins latency_rec_0/S_AXI]
    puts "LATREC: latency_rec_0/S_AXI on axi_smc/$mi"
} else {
    # Refresh by IP name (update_module_reference does not accept a BD cell on every version).
    if {[catch {update_module_reference [get_ips -quiet BRAM_latency_rec_0_*]} msg]} {
        puts "LATREC WARNING: could not refresh latency_rec_0 ($msg). If Vivado shows a\
              'Refresh Changed Modules' banner, click it; otherwise this is harmless."
    } else {
        puts "LATREC: latency_rec_0 already present, refreshed"
    }
}

latrec_connect processing_system7_0/FCLK_CLK0          latency_rec_0/s_axi_aclk
latrec_connect rst_ps7_0_50M/peripheral_aresetn        latency_rec_0/s_axi_aresetn
latrec_connect OrderBook_0/update_done                 latency_rec_0/event_done
latrec_connect OrderBook_0/dbg_latency                 latency_rec_0/event_latency
latrec_connect OrderBook_0/dbg_event_start             latency_rec_0/event_start

set seg [get_bd_addr_segs -quiet -of_objects [get_bd_intf_pins latency_rec_0/S_AXI]]
if {[llength [get_bd_addr_segs -quiet processing_system7_0/Data/SEG_latency_rec_0*]] == 0} {
    assign_bd_address -offset 0x43C00000 -range 512K \
        -target_address_space [get_bd_addr_spaces processing_system7_0/Data] $seg
}
puts "LATREC: address map:"
foreach s [get_bd_addr_segs processing_system7_0/Data/*] {
    puts "  $s  [get_property OFFSET $s]  [get_property RANGE $s]"
}

validate_bd_design
save_bd_design
puts "LATREC: block design updated"

if {!$LATREC_BUILD} { return }

# ---------------------------------------------------------------------------
# 4. Rebuild, copy the bitstream for Vitis, export the XSA
# ---------------------------------------------------------------------------
generate_target all [get_files BRAM.bd]
update_compile_order -fileset sources_1
reset_run synth_1
reset_run impl_1
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
set status [get_property STATUS [get_runs impl_1]]
puts "LATREC: impl_1 status = $status"
if {[string first "Complete" $status] < 0} { error "LATREC: implementation failed: $status" }

open_run impl_1
report_timing_summary -file [file join $out_dir timing_summary_routed.rpt] -warn_on_violation
report_utilization    -file [file join $out_dir utilization_placed.rpt]
set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
set impl_dir [get_property DIRECTORY [get_runs impl_1]]
foreach f {BRAM_wrapper.bit BRAM_wrapper.ltx} {
    if {[file exists [file join $impl_dir $f]]} { file copy -force [file join $impl_dir $f] $out_dir }
}
# Vitis programs lobster_ddr_loader/_ide/bitstream/TradingSystem_wrapper.bit (path without spaces).
set vitis_bit [file join [file dirname [file dirname $proj_root]] Vitis TradingSystem \
               lobster_ddr_loader _ide bitstream TradingSystem_wrapper.bit]
if {[file isdirectory [file dirname $vitis_bit]]} {
    file copy -force [file join $impl_dir BRAM_wrapper.bit] $vitis_bit
    puts "LATREC: copied bitstream for Vitis to $vitis_bit"
}
write_hw_platform -fixed -include_bit -force [file join $proj_root export TradingSystem_111p111_wrapper.xsa]
puts "LATREC: XSA exported to [file join $proj_root export TradingSystem_111p111_wrapper.xsa]"
puts "LATREC: WNS = $wns ns"
if {$wns < 0} {
    puts "LATREC WARNING: timing not met. Rerun with LATREC_REMOVE_ILA 1 (drops the ILA)."
}
