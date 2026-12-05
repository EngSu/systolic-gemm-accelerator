################################################################################
# Author:        Sumaia A
# Project:       systolic-gemm-accelerator
# Script:        fpga/zedboard/scripts/create_ps_hello.tcl
# Purpose:       Milestone 1 board bring-up. Builds a PS-only Zynq block design
#                for the ZedBoard (no PL logic) and exports an .xsa for Vitis.
# Usage:         From the repository root:
#                  vivado -mode batch -source fpga/zedboard/scripts/create_ps_hello.tcl
# Output:        build/ps_hello/ps_hello.xsa  (build/ is ignored by git)
# Status:        Run 5 Dec 2026; .xsa booted hello_timer on the ZedBoard.
################################################################################

set repo_root [file normalize [file join [file dirname [info script]] .. .. ..]]
set build_dir [file join $repo_root build ps_hello]
set proj_name ps_hello
set part      xc7z020clg484-1

file mkdir $build_dir

# Board files installed from the Vivado Store (Tools > Vivado Store > Boards)
# go to the user's own board store. The GUI reads it, but batch mode only scans
# the install folder, so add the user store to the board search path.
if {[info exists ::env(APPDATA)]} {
    set user_store [file join $::env(APPDATA) Xilinx Vivado [version -short] \
        xhub board_store xilinx_board_store XilinxBoardStore Vivado [version -short] boards]
    if {[file isdirectory $user_store]} {
        set_param board.repoPaths [concat [get_param board.repoPaths] [list $user_store]]
        puts "Board search path: [get_param board.repoPaths]"
    }
}

create_project $proj_name $build_dir -part $part -force

# ZedBoard board files supply the DDR, MIO and clock presets for the PS.
set board [lindex [get_board_parts -quiet -latest_file_version *zedboard*] 0]
if {$board eq ""} {
    error "ZedBoard board files not found. Install them (Vivado: Tools > Vivado Store > Boards) and rerun."
}
set_property board_part $board [current_project]
puts "Using board part: $board"

create_bd_design system

set ps7_vlnv [lindex [lsort [get_ipdefs -all xilinx.com:ip:processing_system7:*]] end]
create_bd_cell -type ip -vlnv $ps7_vlnv ps7

# Apply the ZedBoard preset (DDR3, UART1 on MIO 48-49) and bring DDR and
# FIXED_IO out to the top level.
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 \
    -config {make_external "FIXED_IO, DDR" apply_board_preset "1" Master "Disable" Slave "Disable"} \
    [get_bd_cells ps7]

# PS only: no AXI master port and no PL clock in use for this milestone.
set_property -dict [list \
    CONFIG.PCW_USE_M_AXI_GP0 {0} \
    CONFIG.PCW_EN_CLK0_PORT  {0} \
    CONFIG.PCW_EN_RST0_PORT  {0} \
] [get_bd_cells ps7]

validate_bd_design
save_bd_design

set bd_file [get_files system.bd]
generate_target all $bd_file
set wrapper [make_wrapper -files $bd_file -top]
add_files -norecurse $wrapper
set_property top system_wrapper [current_fileset]
update_compile_order -fileset sources_1

# A PS-only design needs no bitstream: export the hardware description only.
set xsa [file join $build_dir ${proj_name}.xsa]
write_hw_platform -fixed -force -file $xsa
puts "Wrote $xsa"
