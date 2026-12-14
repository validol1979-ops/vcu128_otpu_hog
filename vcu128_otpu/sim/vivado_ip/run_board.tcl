open_project [lindex $argv 0]
puts "PROJECT_XPM: [get_property XPM_LIBRARIES [current_project]]"
puts "DEFINES: [get_property VERILOG_DEFINE [get_filesets sim_1]]"
puts "SYNTH_GENERICS: [get_property generic [get_filesets sources_1]]"
if {"OTPU_XILINX_XPM" ni [get_property VERILOG_DEFINE [get_filesets sources_1]]} {error "XPM backend disabled"}
puts "IPS: [get_ips]"
if {[llength [get_ips -quiet *jtag*]]} {error "unexpected JTAG IP"}
set fs [get_filesets sim_1]
set sim_generics {}
foreach g [get_property generic [get_filesets sources_1]] {
    if {[lindex [split $g =] 0] ni {S P2 CORE_DIV8 CORE_KHZ HBM_400 F450 ARCH_HASH}} continue
    if {[regexp {^([^=]+)=[0-9]+'h([0-9a-fA-F]+)$} $g -> name value]} {
        set n [expr 0x$value]
        if {$n > 0x7fffffff} {set n [expr {$n - 0x100000000}]}
        set g "$name=$n"
    }
    lappend sim_generics $g
}
# Bind the synthesis-facing RTL to behavioral models of the catalog IPs.
# The system-level Verilator runs also exercise the simulation-only ISA checks.
set options [list top otpu_vcu128_top generic $sim_generics \
    VERILOG_DEFINE [concat [get_property VERILOG_DEFINE $fs] SYNTHESIS] \
    xsim.elaborate.xelab.more_options " --dup_entity_as_module --O0" \
    xsim.elaborate.mt_level 4 xsim.elaborate.debug_level off]
set saved {}
foreach {key value} $options {dict set saved $key [get_property $key $fs]}
try {
    foreach {key value} $options {set_property $key $value $fs}
    generate_target simulation [get_ips]
    launch_simulation -step compile
    launch_simulation -step elaborate
} finally {
    dict for {key value} $saved {
        set_property $key $value $fs
    }
    close_project
}
puts "PASS BOARD SIMULATION ELABORATION"
