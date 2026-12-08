################################################################################
# Author:        Sumaia A
# Project:       systolic-gemm-accelerator
# Script:        fpga/zedboard/scripts/create_m4b_bram.tcl
# Purpose:       Milestone 4b. M4a system plus the BRAM path: an AXI BRAM
#                Controller on M_AXI_GP0 (ARM writes packed operands into a
#                true dual-port block RAM), and bram_stream_reader streaming
#                them from the RAM's second port into gemm0/s_axis.
#                One bitstream supports SRC_SEL 0, 1 and 2.
# Usage:         From the repository root:
#                  vivado -mode batch -source fpga/zedboard/scripts/create_m4b_bram.tcl
#                  (optional: -tclargs ROWS K COLS, default 4 4 4;
#                   other sizes build in build/m4b_bram_<ROWS>x<K>x<COLS>/)
# Outputs:       build/m4b_bram/m4b_bram.xsa and .bit   (ignored by git)
#                reports/m4b_bram_100mhz/<ROWS>x<K>x<COLS>/*.rpt   (tracked)
# Notes:         gemm0 at 0x43C0_0000 (4 KB); BRAM window at 0x4000_0000 (4 KB,
#                one RAMB36). Reader NUM_WORDS = K*ceil((ROWS+COLS)/2), read
#                latency 1 (Block Memory Generator in BRAM Controller mode).
#                Compiles pe_os_sync.v only (see docs/design/pe_variants.md).
# Status:        Written for Vivado 2025.2; not yet run.
################################################################################

set ROWS 4; set K 4; set COLS 4
if {$argc == 3} { lassign $argv ROWS K COLS }
if {$ROWS > 16 || $COLS > 16 || $K > 255} { error "Limits: ROWS, COLS <= 16, K <= 255" }

set repo_root [file normalize [file join [file dirname [info script]] .. .. ..]]
# 4x4x4 keeps build/m4b_bram; other sizes get their own folder.
set cfg ${ROWS}x${K}x${COLS}
set build_dir [file join $repo_root build [expr {$cfg eq "4x4x4" ? "m4b_bram" : "m4b_bram_$cfg"}]]
set rpt_dir   [file join $repo_root reports m4b_bram_100mhz ${ROWS}x${K}x${COLS}]
set part      xc7z020clg484-1
set base_addr 0x43C00000
set bram_addr 0x40000000
set num_words [expr {$K * (($ROWS + $COLS + 1) / 2)}]
if {$num_words * 4 > 4096} { error "Packed operands ($num_words words) do not fit the 4 KB BRAM window." }
file mkdir $build_dir $rpt_dir

# Same board-store handling as create_ps_hello.tcl.
if {[info exists ::env(APPDATA)]} {
    set user_store [file join $::env(APPDATA) Xilinx Vivado [version -short] \
        xhub board_store xilinx_board_store XilinxBoardStore Vivado [version -short] boards]
    if {[file isdirectory $user_store]} {
        set_param board.repoPaths [concat [get_param board.repoPaths] [list $user_store]]
    }
}

create_project m4b_bram $build_dir -part $part -force
set board [lindex [get_board_parts -quiet -latest_file_version *zedboard*] 0]
if {$board eq ""} { error "ZedBoard board files not found (see create_ps_hello.tcl)." }
set_property board_part $board [current_project]

# Accelerator RTL: the shipped synchronous-reset PE only.
set rtl [list \
    rtl/pe/experimental/pe_os_sync.v \
    rtl/array/os/os_array_param.v \
    rtl/memory/gemm_sync_bank.v \
    rtl/control/os_mem_prefetch_ctrl.v \
    rtl/top/os_gemm_banked_top.v \
    rtl/loader/operand_loader.v \
    rtl/stream/result_streamer.v \
    rtl/axi/gemm_accel_axi_top.v \
    rtl/stream/bram_stream_reader.v ]
foreach f $rtl {
    set p [file join $repo_root $f]
    if {![file exists $p]} { error "Missing RTL: $p" }
    add_files -norecurse $p
}
update_compile_order -fileset sources_1

create_bd_design system

# Processing system: ZedBoard preset, GP0 master, FCLK_CLK0 = 100 MHz.
set ps7_vlnv [lindex [lsort [get_ipdefs -all xilinx.com:ip:processing_system7:*]] end]
create_bd_cell -type ip -vlnv $ps7_vlnv ps7
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 \
    -config {make_external "FIXED_IO, DDR" apply_board_preset "1" Master "Disable" Slave "Disable"} \
    [get_bd_cells ps7]
set_property -dict [list \
    CONFIG.PCW_USE_M_AXI_GP0             {1} \
    CONFIG.PCW_EN_CLK0_PORT              {1} \
    CONFIG.PCW_EN_RST0_PORT              {1} \
    CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ  {100} \
] [get_bd_cells ps7]

# The accelerator as an RTL module reference.
create_bd_cell -type module -reference gemm_accel_axi_top gemm0
set_property -dict [list CONFIG.ROWS $ROWS CONFIG.K $K CONFIG.COLS $COLS] [get_bd_cells gemm0]
if {[llength [get_bd_intf_pins -quiet gemm0/s_axi]] != 1} {
    error "Vivado did not infer the s_axi AXI4-Lite interface on gemm0."
}
# BRAM path: AXI BRAM Controller -> true dual-port BRAM -> reader -> gemm0/s_axis.
set bc_vlnv  [lindex [lsort [get_ipdefs -all xilinx.com:ip:axi_bram_ctrl:*]] end]
set bmg_vlnv [lindex [lsort [get_ipdefs -all xilinx.com:ip:blk_mem_gen:*]] end]
create_bd_cell -type ip -vlnv $bc_vlnv bram_ctrl
set_property -dict [list CONFIG.SINGLE_PORT_BRAM {1} CONFIG.DATA_WIDTH {32}] [get_bd_cells bram_ctrl]
create_bd_cell -type ip -vlnv $bmg_vlnv bram
set_property -dict [list CONFIG.use_bram_block {BRAM_Controller} \
    CONFIG.Memory_Type {True_Dual_Port_RAM}] [get_bd_cells bram]
connect_bd_intf_net [get_bd_intf_pins bram_ctrl/BRAM_PORTA] [get_bd_intf_pins bram/BRAM_PORTA]

create_bd_cell -type module -reference bram_stream_reader reader
set_property -dict [list CONFIG.NUM_WORDS $num_words CONFIG.READ_LATENCY {1} CONFIG.FIFO_DEPTH {4}] [get_bd_cells reader]
foreach ip {reader/BRAM_PORT reader/m_axis gemm0/s_axis} {
    if {[llength [get_bd_intf_pins -quiet $ip]] != 1} { error "Interface $ip was not inferred." }
}
connect_bd_intf_net [get_bd_intf_pins reader/BRAM_PORT] [get_bd_intf_pins bram/BRAM_PORTB]
connect_bd_intf_net [get_bd_intf_pins reader/m_axis]    [get_bd_intf_pins gemm0/s_axis]
connect_bd_net [get_bd_pins gemm0/stream_start_o] [get_bd_pins reader/start]

# GP0 -> interconnect -> gemm0/s_axi and bram_ctrl/S_AXI, with clocks and resets.
apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
    -config {Clk_master {Auto} Clk_slave {Auto} Clk_xbar {Auto} Master {/ps7/M_AXI_GP0} Slave {/gemm0/s_axi} ddr_seg {Auto} intc_ip {Auto} master_apm {0}} \
    [get_bd_intf_pins gemm0/s_axi]
apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
    -config {Clk_master {Auto} Clk_slave {Auto} Clk_xbar {Auto} Master {/ps7/M_AXI_GP0} Slave {/bram_ctrl/S_AXI} ddr_seg {Auto} intc_ip {Auto} master_apm {0}} \
    [get_bd_intf_pins bram_ctrl/S_AXI]
# The reader shares the accelerator's clock and reset.
connect_bd_net [get_bd_pins ps7/FCLK_CLK0] [get_bd_pins reader/clk]
connect_bd_net [get_bd_pins [get_bd_cells -filter {VLNV =~ *proc_sys_reset*}]/peripheral_aresetn] [get_bd_pins reader/rst_n]

# Fixed address so software and the write-up agree.
set seg [get_bd_addr_segs -of_objects [get_bd_addr_spaces ps7/Data] -filter {NAME =~ *gemm0*}]
if {$seg eq ""} { assign_bd_address; set seg [get_bd_addr_segs -of_objects [get_bd_addr_spaces ps7/Data] -filter {NAME =~ *gemm0*}] }
set_property offset $base_addr $seg
set_property range 4K $seg
puts "gemm0 at [get_property offset $seg], range [get_property range $seg]"
set bseg [get_bd_addr_segs -of_objects [get_bd_addr_spaces ps7/Data] -filter {NAME =~ *bram_ctrl*}]
if {$bseg eq ""} { error "BRAM controller has no address segment." }
set_property offset $bram_addr $bseg
set_property range 4K $bseg
puts "bram_ctrl at [get_property offset $bseg], range [get_property range $bseg]"

validate_bd_design
save_bd_design

set bd_file [get_files system.bd]
generate_target all $bd_file
add_files -norecurse [make_wrapper -files $bd_file -top]
set_property top system_wrapper [current_fileset]
update_compile_order -fileset sources_1

# Build. All timing comes from the PS7 IP's FCLK_CLK0 clock constraint (10 ns).
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
    error "Implementation did not finish. See [get_property DIRECTORY [get_runs impl_1]]"
}

open_run impl_1
report_timing_summary -max_paths 10 -report_unconstrained -file [file join $rpt_dir timing_summary_routed.rpt]
report_utilization                     -file [file join $rpt_dir utilization_routed.rpt]
report_utilization -hierarchical       -file [file join $rpt_dir utilization_hier_routed.rpt]
report_clocks                          -file [file join $rpt_dir clocks.rpt]
report_drc                             -file [file join $rpt_dir drc_routed.rpt]
report_methodology                     -file [file join $rpt_dir methodology_routed.rpt]

set wns [get_property SLACK [get_timing_paths -delay_type max -max_paths 1]]
set whs [get_property SLACK [get_timing_paths -delay_type min -max_paths 1]]
set fp [open [file join $rpt_dir summary.txt] w]
puts $fp "config=${ROWS}x${K}x${COLS} fclk0_mhz=[get_property CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ [get_bd_cells ps7]]"
puts $fp "base_addr=$base_addr bram_addr=$bram_addr wns_ns=$wns whs_ns=$whs"
foreach prim {LUT FD DSP48E1 RAM32M RAMB18E1 RAMB36E1} {
    puts $fp "$prim=[llength [get_cells -quiet -hier -filter "REF_NAME =~ ${prim}*"]]"
}
close $fp
puts "TIMING: WNS=$wns ns, WHS=$whs ns (both must be >= 0)"

file copy -force [glob [file join [get_property DIRECTORY [get_runs impl_1]] *.bit]] [file join $build_dir m4b_bram.bit]
write_hw_platform -fixed -include_bit -force -file [file join $build_dir m4b_bram.xsa]
puts "Wrote [file join $build_dir m4b_bram.xsa] and m4b_bram.bit; reports in $rpt_dir"
