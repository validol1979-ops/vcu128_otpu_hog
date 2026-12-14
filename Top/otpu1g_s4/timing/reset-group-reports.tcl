proc report_stack_reset_timing {out} {
    set sync [get_cells -quiet {g_hrst.u_h_rst_sync/arststages_ff_reg[3]}]
    if {[llength $sync] != 1 || ![get_property ASYNC_REG $sync]} {
        error "Missing last ASYNC_REG stage of common HBM reset synchronizer"
    }
    set sync_c [get_pins -of_objects $sync -filter {REF_PIN_NAME == C}]
    set sync_q [get_pins -of_objects $sync -filter {REF_PIN_NAME == Q}]
    set sync_loads [get_pins -leaf -of_objects [get_nets -segments -of_objects $sync_q]         -filter {DIRECTION == IN}]
    if {[llength $sync_loads] != 2} {error "Expected two common reset loads"}
    set launches {}
    set destinations {}
    set release_clears {}
    foreach stack {0 1} {
        set release [get_cells -quiet [format {g_stack_axi_reset.g_stack[%d].u_release} $stack]]
        if {[llength $release] != 1 || [get_property REF_NAME $release] ne "FDCE" ||
            ![get_property DONT_TOUCH $release]} {
            error "Missing preserved FDCE reset-release register for HBM stack $stack"
        }
        set release_d [get_pins -of_objects $release -filter {REF_PIN_NAME == CLR}]
        if {$release_d ni $sync_loads} {error "Stack $stack does not use common reset output"}
        lappend release_clears $release_d
        set release_clk [get_pins -of_objects $release -filter {REF_PIN_NAME == C}]
        set source_clk [get_clocks -of_objects $sync_c]
        if {[llength $source_clk] != 1 || [get_clocks -of_objects $release_clk] ne $source_clk} {
            error "HBM reset stages do not use the same timing clock"
        }
        lappend launches $release_clk
        set release_q [get_pins -of_objects $release -filter {REF_PIN_NAME == Q}]
        set pins [get_pins -leaf -of_objects [get_nets -segments -of_objects $release_q]             -filter {REF_PIN_NAME == ARESET_N}]
        set stack_pattern [format {*HBM_ONE_STACK_INTF<%d>_INST/*} $stack]
        if {[llength $pins] != 16 || [llength [lsearch -all [get_property NAME $pins] $stack_pattern]] != 16} {
            error "HBM stack $stack reset pin set is incomplete or crosses stacks"
        }
        lappend destinations {*}$pins
    }
    foreach {kind type mask} {recovery max -setup removal min -hold} {
        foreach {hop sources targets count} [list synchronizer $sync_c $release_clears 2 release $launches $destinations 32] {
            set paths [get_timing_paths -quiet -from $sources -to $targets $mask -nworst 1 -max_paths $count]
            if {[llength $paths] != $count} {error "Incomplete $kind coverage for $hop"}
            set slacks [lsort -real [get_property SLACK $paths]]
            puts "HBM STACK RESET $hop $kind endpoints=$count worst=[lindex $slacks 0]"
            report_timing -from $sources -to $targets -delay_type $type -nworst 1 -max_paths $count                 -file [file join $out hbm_stack_reset_${hop}_$kind.rpt]
        }
    }
}

proc report_reset_groups {out} {
    report_stack_reset_timing $out
}
