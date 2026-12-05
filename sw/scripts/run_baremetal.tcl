################################################################################
# Author:        Sumaia A
# Project:       systolic-gemm-accelerator
# Script:        sw/scripts/run_baremetal.tcl
# Purpose:       Load and start a bare-metal program on the ZedBoard over JTAG
#                with XSDB, without the Vitis IDE. Used by every milestone so
#                each variant is loaded the same way.
# Usage (repo root, PowerShell):
#   & 'C:\AMD_VitisEmbedded\2025.2\Vitis\bin\xsdb.bat' sw/scripts/run_baremetal.tcl `
#       <program.elf> <ps7_init.tcl> [bitstream.bit]
# Board:         JTAG boot (JP8, JP9, JP10 at GND), USB on J17 (JTAG) and
#                J14 (UART, 115200 8N1). Open the serial terminal first.
# Status:        Used on the ZedBoard 5 Dec 2026 (hello_timer, PS only).
################################################################################

if {[llength $argv] < 2} {
    puts "usage: xsdb run_baremetal.tcl <program.elf> <ps7_init.tcl> \[bitstream.bit\]"
    exit 1
}
set elf      [file normalize [lindex $argv 0]]
set ps7_init [file normalize [lindex $argv 1]]
set bit      [expr {[llength $argv] > 2 ? [file normalize [lindex $argv 2]] : ""}]

foreach f [list $elf $ps7_init] {
    if {![file exists $f]} { puts "ERROR: file not found: $f"; exit 1 }
}

connect
puts "JTAG targets:"
puts [targets]

# Whole-system reset through the APU, so every run starts from the same state.
targets -set -nocase -filter {name =~ "APU*"}
rst -system
after 1000

# Bitstream first (if any), then PS init. ps7_post_config enables the PS-PL
# level shifters, so it must come after the PL is configured.
if {$bit ne ""} {
    if {![file exists $bit]} { puts "ERROR: file not found: $bit"; exit 1 }
    puts "Programming PL: $bit"
    fpga -file $bit
}
source $ps7_init
ps7_init
ps7_post_config

# Load the program on core 0 and start it.
targets -set -nocase -filter {name =~ "*A9*#0"}
rst -processor
puts "Downloading: $elf"
dow $elf
con
puts "Program started. Output is on the UART terminal."
after 2000
disconnect
exit 0
