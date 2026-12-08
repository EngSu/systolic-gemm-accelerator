################################################################################
# Author:        Sumaia A
# Project:       systolic-gemm-accelerator
# Script:        fpga/zedboard/scripts/create_m4_unified.tcl
# Purpose:       Milestone 4a. Same Zynq system as M2, with the unified top
#                gemm_accel_axi_top on M_AXI_GP0 (FCLK_CLK0 = 100 MHz). One
#                bitstream measures three load paths over GP0: legacy staging
#                registers, packed GP push (LOAD_DATA), and the hardware
#                CYCLES / LOAD_CYCLES counters. The s_axis port is left
#                unconnected here (inputs tied to 0); M4b connects it.
#                Runs synthesis, implementation and bitstream, writes timing and
#                utilization reports, and exports an .xsa that includes the
#                bitstream.
# Usage:         From the repository root:
#                  vivado -mode batch -source fpga/zedboard/scripts/create_m4_unified.tcl
#                  (optional: -tclargs ROWS K COLS, default 4 4 4)
# Outputs:       build/m4_unified/m4_unified.xsa and .bit   (ignored by git)
#                reports/m4_unified_100mhz/<ROWS>x<K>x<COLS>/*.rpt   (tracked)
# Notes:         Accelerator base address 0x43C0_0000, 4 KB window.
#                Compiles pe_os_sync.v only (see docs/design/pe_variants.md).
# Status:        Written for Vivado 2025.2; not yet run.
################################################################################

set ROWS 4; set K 4; set COLS 4
if {$argc == 3} { lassign $argv ROWS K COLS }
if {$ROWS > 16 || $COLS > 16 || $K > 255} { error "Limits: ROWS, COLS <= 16, K <= 255" }

set repo_root [file normalize [file join [file dirname [info script]] .. .. ..]]
set build_dir [file join $repo_root build m4_unified]
set rpt_dir   [file join $repo_root reports m4_unified_100mhz ${ROWS}x${K}x${COLS}]
set part      xc7z020clg484-1
set base_addr 0x43C00000
file mkdir $build_dir $rpt_dir

# Same board-store handling as create_ps_hello.tcl.
if {[info exists ::env(APPDATA)]} {
    set user_store [file join $::env(APPDATA) Xilinx Vivado [version -short] \
        xhub board_store xilinx_board_store XilinxBoardStore Vivado [version -short] boards]
    if {[file isdirectory $user_store]} {
        set_param board.repoPaths [concat [get_param board.repoPaths] [list $user_store]]
    }
}

create_project m4_unified $build_dir -part $part -force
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
    rtl/axi/gemm_accel_axi_top.v ]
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
# Stream port unused in M4a. The block design ties unconnected inputs to 0,
# and the stream inputs only reach the loader when SRC_SEL = 2.

# Connect GP0 -> interconnect -> gemm0/s_axi, with clocks and a reset block.
apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
    -config {Clk_master {Auto} Clk_slave {Auto} Clk_xbar {Auto} Master {/ps7/M_AXI_GP0} Slave {/gemm0/s_axi} ddr_seg {Auto} intc_ip {Auto} master_apm {0}} \
    [get_bd_intf_pins gemm0/s_axi]

# Fixed address so software and the write-up agree.
set seg [get_bd_addr_segs -of_objects [get_bd_addr_spaces ps7/Data] -filter {NAME =~ *gemm0*}]
if {$seg eq ""} { assign_bd_address; set seg [get_bd_addr_segs -of_objects [get_bd_addr_spaces ps7/Data] -filter {NAME =~ *gemm0*}] }
set_property offset $base_addr $seg
set_property range 4K $seg
puts "gemm0 at [get_property offset $seg], range [get_property range $seg]"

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
puts $fp "base_addr=$base_addr wns_ns=$wns whs_ns=$whs"
foreach prim {LUT FD DSP48E1 RAM32M RAMB18E1 RAMB36E1} {
    puts $fp "$prim=[llength [get_cells -quiet -hier -filter "REF_NAME =~ ${prim}*"]]"
}
close $fp
puts "TIMING: WNS=$wns ns, WHS=$whs ns (both must be >= 0)"

file copy -force [glob [file join [get_property DIRECTORY [get_runs impl_1]] *.bit]] [file join $build_dir m4_unified.bit]
write_hw_platform -fixed -include_bit -force -file [file join $build_dir m4_unified.xsa]
puts "Wrote [file join $build_dir m4_unified.xsa] and m4_unified.bit; reports in $rpt_dir"
