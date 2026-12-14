source [file join [file dirname [file normalize [info script]]] reset-group-reports.tcl]

proc checked_timing {out stage} {
    set report_path [file join $out timing_$stage.rpt]
    report_timing_summary -report_unconstrained -file $report_path
    set fd [open $report_path]
    set report [read $fd]
    close $fd
    if {![regexp {TNS Total Endpoints[^\n]*\n[- \t]+\n[ \t]*([^\n]+)} $report -> row]} {
        error "INVALID $stage: missing endpoint summary"
    }
    lassign [regexp -all -inline {\S+} $row] wns tns setup_failed setup_total whs ths hold_failed hold_total wpws tpws pulse_failed pulse_total
    if {![string is integer -strict $setup_total] || $setup_total < 100000 ||
        [llength [get_cells -hier -quiet -filter {IS_BLACKBOX == 1}]]} {
        error "INVALID $stage: missing timing coverage or black box"
    }
    foreach {domain period} {h 2.500 u 5.000} {
        set pin [get_pins -quiet g_hbm_400_clocks.u_bufg_${domain}/O]
        set clock [get_clocks -quiet -of_objects $pin]
        if {[llength $pin] != 1 || [llength $clock] != 1 ||
            abs([get_property PERIOD $clock] - $period) > 0.003} {
            error "INVALID $stage: expected one $period ns clock at BUFGCE_DIV $domain"
        }
        if {abs([lindex [get_property WAVEFORM $clock] 0]) > 0.003 ||
            [get_property CLOCK_DELAY_GROUP [get_nets -of_objects $pin]] ne "hbm_axi_2to1"} {
            error "INVALID $stage: wrong clock phase or missing CLOCK_DELAY_GROUP at $pin"
        }
        set clock_$domain $clock
    }
    if {[get_property MASTER_CLOCK $clock_u] ne [get_property NAME $clock_h] ||
        [get_property SOURCE_PINS $clock_h] ne "u_mmcm/CLKOUT3" ||
        [get_property SOURCE_PINS $clock_u] ne "g_hbm_400_clocks.u_bufg_u/O"} {
        error "INVALID $stage: expected both clocks from MMCM CLKOUT3 with divide by two for uclk"
    }
    foreach {name want} {core_mmcm 5.000 clk100_mmcm 10.000 eth_clk_mmcm 8.000} {
        set clock [get_clocks -quiet $name]
        if {[llength $clock] != 1 || abs([get_property PERIOD $clock] - $want) > 0.003} {
            error "INVALID $stage: $name expected $want ns"
        }
    }
    foreach check {no_clock constant_clock pulse_width_clock multiple_clock generated_clocks loops partial_input_delay partial_output_delay latch_loops} {
        if {[string first "checking $check (0)" $report] < 0} {
            error "INVALID $stage: $check"
        }
    }
    foreach expected {
        {There are 0 pins that are not constrained for maximum delay.}
        {There are 0 input ports with no input delay specified.}
        {There are 0 ports with no output delay specified.}
    } {
        if {[string first $expected $report] < 0} {
            error "INVALID $stage: $expected"
        }
    }
    if {![regexp {checking unconstrained_internal_endpoints \((\d+)\)} $report -> unconstrained] ||
        $unconstrained > 13} {
        error "INVALID $stage: unexpected unconstrained endpoints"
    }
    set wns [get_property SLACK [get_timing_paths -setup -max_paths 1]]
    set whs [get_property SLACK [get_timing_paths -hold -max_paths 1]]
    set fd [open [file join $out stages.log] a]
    puts $fd "[clock format [clock seconds] -format {%Y-%m-%dT%H:%M:%S%z}] $stage WNS=$wns TNS=$tns WHS=$whs THS=$ths WPWS=$wpws TPWS=$tpws setup=$setup_failed/$setup_total hold=$hold_failed/$hold_total pulse=$pulse_failed/$pulse_total"
    close $fd
    switch -- $stage {
        synth - opt {
            if {$wns < 0} {error "STOP at $stage: WNS=$wns"}
        }

        placed - hold_fixed {
            if {$stage eq "placed" && $wns >= 0 && ($whs < -0.4 || $ths < -1000)} {
                puts "HOLD FIX: placed setup passed, WHS=$whs THS=$ths"
                phys_opt_design -aggressive_hold_fix
                write_checkpoint -force [file join $out hold_fix.dcp]
                checked_timing $out hold_fixed
                return
            }
            report_stack_reset_timing $out
            if {$wns < 0 || $whs < -0.4 || $ths < -1000} {
                error "STOP before route: WNS=$wns WHS=$whs THS=$ths"
            }
        }
        routed {
            if {$whs < 0 || ($wns < 0 && ($wns <= -0.2 || $setup_failed >= 200))} {
                error "STOP after route: WNS=$wns WHS=$whs setup violations=$setup_failed"
            }
        }
        final {
            if {$unconstrained != 0 || $wns < 0 || $whs < 0 || $wpws < 0 ||
                $tns != 0 || $ths != 0 || $tpws != 0 ||
                $setup_failed != 0 || $hold_failed != 0 || $pulse_failed != 0} {
                error "STOP before bitstream: $row"
            }
            set route_path [file join $out route_status.rpt]
            report_route_status -file $route_path
            set fd [open $route_path]
            set route [read $fd]
            close $fd
            if {![regexp {# of routable nets[^:]*:\s+(\d+)} $route -> routable] ||
                ![regexp {# of fully routed nets[^:]*:\s+(\d+)} $route -> routed] ||
                ![regexp {# of nets with routing errors[^:]*:\s+(\d+)} $route -> errors] ||
                $routable == 0 || $routable != $routed || $errors != 0} {
                error "STOP before bitstream: incomplete routing"
            }
            set skew_path [file join $out bus_skew.rpt]
            report_bus_skew -file $skew_path
            set fd [open $skew_path]
            set skew [read $fd]
            close $fd
            if {[string first {Slack (MET)} $skew] < 0 ||
                [string first {Slack (VIOLATED)} $skew] >= 0} {
                error "STOP before bitstream: bus skew missing or violated"
            }
            report_drc -file [file join $out drc.rpt]
            if {[llength [get_drc_violations -quiet -filter {SEVERITY == Error}]]} {
                error "STOP before bitstream: implementation DRC errors"
            }
            report_methodology -file [file join $out methodology.rpt]
            report_cdc -file [file join $out cdc.rpt]
            report_utilization -file [file join $out utilization_final.rpt]
            report_clocks -file [file join $out clocks_final.rpt]
        }
        default {error "Unknown timing stage $stage"}
    }
}
