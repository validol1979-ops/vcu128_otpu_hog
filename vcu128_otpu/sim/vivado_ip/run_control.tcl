# vivado -mode batch -source run_control.tcl -tclargs <empty scratch directory>
set here [file dirname [file normalize [info script]]]
set board [file normalize "$here/../.."]
set out [file normalize [lindex $argv 0]]
if {[llength $argv] != 1 || [file exists $out/test.xpr]} {error "specify a fresh simulation directory"}
create_project test $out -part xcvu37p-fsvh2892-2L-e
foreach name {vcu128_control_cdc vcu128_control_xbar} {
    import_ip -files $board/ip/$name/$name.xci
}
set_property XPM_LIBRARIES {XPM_CDC} [current_project]
add_files -fileset sim_1 [list $board/src/vcu128_control_link.sv $here/tb_control.sv]
set_property top tb_control [get_filesets sim_1]
set_property xsim.simulate.runtime 0ns [get_filesets sim_1]
launch_simulation
run all
close_sim
set f [open $out/test.sim/sim_1/behav/xsim/simulate.log]; set log [read $f]; close $f
if {![string match {*PASS VIVADO CONTROL*} $log]} {error "AXI4-Lite regression failed"}
