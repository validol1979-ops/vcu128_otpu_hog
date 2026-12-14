# vivado -mode batch -source generate_models.tcl -tclargs <fresh simulation directory>
if {[llength $argv] != 1} {error "specify a fresh simulation directory"}
set out [file normalize [lindex $argv 0]]
set root [file normalize [file join [file dirname [info script]] ../../..]]
set manifest [open "$root/Top/otpu1g_s4/list/ips.src"]
set entries [split [read $manifest] "\n"]
close $manifest
create_project models $out -part xcvu37p-fsvh2892-2L-e
foreach entry $entries {
    set name [file rootname [file tail $entry]]
    if {![string match vcu128_* $name]} continue
    import_ip -files [file join $root $entry]
    generate_target simulation [get_ips $name]
}
close_project
