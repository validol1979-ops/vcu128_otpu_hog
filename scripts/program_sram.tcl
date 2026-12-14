# Usage: vivado -mode batch -source scripts/program_sram.tcl -tclargs list
#        vivado -mode batch -source scripts/program_sram.tcl -tclargs SERIAL absolute.bit
proc program_sram {args} {
    set list_only [expr {$args eq "list"}]
    if {!$list_only} {
        if {[llength $args] != 2} {error "Specify list or SERIAL file.bit"}
        lassign $args serial image
        set image [file normalize $image]
        if {![file isfile $image] || [file extension $image] ne ".bit"} {
            error "Missing .bit file: $image"
        }
        set f [open $image rb]
        set header [read $f 512]
        close $f
        if {[string first "xcvu37p-fsvh2892-2L-e" $header] < 0 ||
            [string first "otpu_vcu128_top" $header] < 0} {
            error "Expected an otpu_vcu128_top bitstream for xcvu37p-fsvh2892-2L-e"
        }
    }
    open_hw_manager
    connect_hw_server -url localhost:3121
    set matches {}
    foreach target [get_hw_targets -quiet] {
        set id [lindex [split $target /] end]
        puts "JTAG target $target   SERIAL=$id"
        if {!$list_only && $id eq $serial} {lappend matches $target}
    }
    if {$list_only} {return}
    if {[llength $matches] != 1} {error "Expected one matching JTAG serial"}
    set t [lindex $matches 0]
    current_hw_target $t
    set_property PARAM.FREQUENCY 3750000 $t
    open_hw_target $t
    set devices [get_hw_devices -quiet -of_objects $t xcvu37p*]
    if {[llength $devices] != 1} {error "Expected one xcvu37p on this target"}
    set d [lindex $devices 0]
    current_hw_device $d
    set_property PROGRAM.FILE $image $d
    program_hw_devices $d
    refresh_hw_device -quiet $d
    close_hw_target $t
    puts "SRAM programmed. Run ./board info after the Ethernet link comes up."
}
set rc [catch {program_sram {*}$argv} message]
catch {close_hw_manager}
if {$rc} {puts stderr "ERROR: $message"; exit 1}
exit 0
