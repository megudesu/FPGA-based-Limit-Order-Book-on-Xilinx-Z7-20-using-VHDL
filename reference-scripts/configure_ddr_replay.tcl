# Run in Vivado Tcl Console from the project directory:
#   source scripts/configure_ddr_replay.tcl
#
# Adds a PS DDR -> AXI DMA MM2S -> FeedParser path. Vitis receives the packed
# event binary over UART into DDR, then launches chunked simple-mode DMA.

set project_root [file dirname [file dirname [file normalize [info script]]]]
set project_file [file join $project_root "Trading System.xpr"]
if {[catch {current_project} active_project] || $active_project eq ""} {
    open_project $project_file
} else {
    puts "Using open Vivado project: $active_project"
}

set original_dir [pwd]
set adapter_dir [file join $project_root "Trading System.srcs" "sources_1" "new"]
cd $adapter_dir
add_files -norecurse [list AxiStreamEventAdapter.vhd FeedParserDDR.vhd OrderBookDDR.vhd]
cd $original_dir

set bd_file [get_files -all */BRAM.bd]
if {[llength $bd_file] != 1} {
    error "Expected exactly one BRAM.bd in the project"
}
if {[catch {current_bd_design} active_bd] || $active_bd eq ""} {
    open_bd_design $bd_file
} else {
    puts "Using open block design: $active_bd"
}

# Recompile source order, then recreate module references so current entity ports are loaded.
update_compile_order -fileset sources_1
delete_bd_objs [get_bd_cells FeedParser_0]
delete_bd_objs [get_bd_cells OrderBook_0]
create_bd_cell -type module -reference FeedParserDDR FeedParser_0
create_bd_cell -type module -reference OrderBookDDR OrderBook_0

# Enable the PS high-performance slave port used by PL memory masters.
set_property -dict [list CONFIG.PCW_USE_S_AXI_HP0 {1}] [get_bd_cells processing_system7_0]

# Add simple-mode DMA. Its memory master is 64-bit to match the Zynq HP port;
# its output stream is one complete 128-bit packed event per beat.
if {[llength [get_bd_cells axi_dma_0]]} { delete_bd_objs [get_bd_cells axi_dma_0] }
if {[llength [get_bd_cells axi_dma_0]]} { delete_bd_objs [get_bd_cells axi_dma_0] }
create_bd_cell -type ip -vlnv xilinx.com:ip:axi_dma:7.1 axi_dma_0
set_property -dict [list \
    CONFIG.c_include_sg {0} \
    CONFIG.c_include_mm2s {1} \
    CONFIG.c_include_s2mm {0} \
    CONFIG.c_m_axis_mm2s_tdata_width {64} \
    CONFIG.c_m_axi_mm2s_data_width {64} \
    CONFIG.c_addr_width {32} \
] [get_bd_cells axi_dma_0]

# Connect DMA control to the PS GP0 control interconnect.
set_property CONFIG.NUM_MI {3} [get_bd_cells axi_smc]
connect_bd_intf_net [get_bd_intf_pins axi_smc/M02_AXI] [get_bd_intf_pins axi_dma_0/S_AXI_LITE]

# Connect PL DMA reads to PS DDR through HP0.
if {[llength [get_bd_cells axi_hp_interconnect_0]]} { delete_bd_objs [get_bd_cells axi_hp_interconnect_0] }
create_bd_cell -type ip -vlnv xilinx.com:ip:axi_interconnect:2.1 axi_hp_interconnect_0
set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {1}] [get_bd_cells axi_hp_interconnect_0]
connect_bd_intf_net [get_bd_intf_pins axi_dma_0/M_AXI_MM2S] [get_bd_intf_pins axi_hp_interconnect_0/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins axi_hp_interconnect_0/M00_AXI] [get_bd_intf_pins processing_system7_0/S_AXI_HP0]

# The DDR stream replaces the current small BRAM event source.
delete_bd_objs [get_bd_cells BRAMStreamer_0]
if {[llength [get_bd_cells ddr_event_adapter_0]]} { delete_bd_objs [get_bd_cells ddr_event_adapter_0] }
if {[llength [get_bd_cells ddr_event_adapter_0]]} { delete_bd_objs [get_bd_cells ddr_event_adapter_0] }
create_bd_cell -type module -reference AxiStreamEventAdapter ddr_event_adapter_0

# DMA AXI4-Stream to event parser input.
connect_bd_net [get_bd_pins axi_dma_0/m_axis_mm2s_tdata]  [get_bd_pins ddr_event_adapter_0/s_axis_tdata]
connect_bd_net [get_bd_pins axi_dma_0/m_axis_mm2s_tvalid] [get_bd_pins ddr_event_adapter_0/s_axis_tvalid]
connect_bd_net [get_bd_pins ddr_event_adapter_0/s_axis_tready] [get_bd_pins axi_dma_0/m_axis_mm2s_tready]
connect_bd_net [get_bd_pins ddr_event_adapter_0/parser_event] [get_bd_pins FeedParser_0/in_event]
connect_bd_net [get_bd_pins ddr_event_adapter_0/parser_valid] [get_bd_pins FeedParser_0/event_valid]
connect_bd_net [get_bd_pins FeedParser_0/input_ready] [get_bd_pins ddr_event_adapter_0/parser_ready]

# Parser-to-book ready/valid and payload.
connect_bd_net [get_bd_pins FeedParser_0/parsed_valid] [get_bd_pins OrderBook_0/parsed_valid]
connect_bd_net [get_bd_pins OrderBook_0/event_ready] [get_bd_pins FeedParser_0/parsed_ready]
connect_bd_net [get_bd_pins FeedParser_0/parsed_type] [get_bd_pins OrderBook_0/parsed_type]
connect_bd_net [get_bd_pins FeedParser_0/parsed_side] [get_bd_pins OrderBook_0/parsed_side]
connect_bd_net [get_bd_pins FeedParser_0/parsed_order_id] [get_bd_pins OrderBook_0/parsed_order_id]
connect_bd_net [get_bd_pins FeedParser_0/parsed_quantity] [get_bd_pins OrderBook_0/parsed_quantity]
connect_bd_net [get_bd_pins FeedParser_0/parsed_price] [get_bd_pins OrderBook_0/parsed_price]

# Shared clock and reset. RTL reset inputs are active high; DMA reset is active low.
connect_bd_net [get_bd_pins processing_system7_0/FCLK_CLK0] \
    [get_bd_pins axi_smc/aclk] \
    [get_bd_pins axi_dma_0/s_axi_lite_aclk] \
    [get_bd_pins axi_dma_0/m_axi_mm2s_aclk] \
    [get_bd_pins axi_dma_0/m_axis_mm2s_aclk] \
    [get_bd_pins processing_system7_0/S_AXI_HP0_ACLK] \
    [get_bd_pins axi_hp_interconnect_0/ACLK] \
    [get_bd_pins axi_hp_interconnect_0/S00_ACLK] \
    [get_bd_pins axi_hp_interconnect_0/M00_ACLK] \
    [get_bd_pins ddr_event_adapter_0/clk] \
    [get_bd_pins FeedParser_0/clk] \
    [get_bd_pins OrderBook_0/clk]
connect_bd_net [get_bd_pins rst_ps7_0_50M/peripheral_reset] \
    [get_bd_pins ddr_event_adapter_0/rst] \
    [get_bd_pins FeedParser_0/rst] \
    [get_bd_pins OrderBook_0/rst]
connect_bd_net [get_bd_pins rst_ps7_0_50M/peripheral_aresetn] \
    [get_bd_pins axi_dma_0/axi_resetn] \
    [get_bd_pins axi_smc/aresetn] \
    [get_bd_pins axi_hp_interconnect_0/ARESETN] \
    [get_bd_pins axi_hp_interconnect_0/S00_ARESETN] \
    [get_bd_pins axi_hp_interconnect_0/M00_ARESETN]

assign_bd_address
validate_bd_design
save_bd_design
generate_target all $bd_file
set wrapper_file [make_wrapper -files $bd_file -top]
add_files -norecurse $wrapper_file
update_compile_order -fileset sources_1
set_property top BRAM_wrapper [current_fileset]
puts "DDR replay path configured. BRAM_wrapper is now the project top."



