# Status toggle synchronizers of bare eth_mac_1g_fifo (MIT verilog-ethernet).
# The vendor eth_mac_fifo.tcl selects wrapped1g_gmii/rgmii_fifo, not this core.
# Apply only to the1G design after clocks are available. Do not load in40G.
# The six destination sync2/sync3 FF get ASYNC_REG; source/edge FF remain normal.
# Keep ordinary timing between sync2 -> sync3 -> edge; only the three async
# source -> first destination paths get a scoped source-period datapath bound.

proc vcu128_eth1g_status_cdc {inst} {
    set prefix [expr {$inst eq "" ? "" : "$inst/"}]
    set rows {}
    foreach direction {rx tx} {
        set width [expr {$direction eq "rx" ? 2 : 1}]
        for {set bit 0} {$bit < $width} {incr bit} {
            set cells {}
            set clocks {}
            # vcu128_otpu_1g_hog: a status output left unconnected is trimmed by synthesis with its
            # whole toggle synchronizer -- nothing to constrain; a partly present chain is an error
            set present 0
            foreach stage {1 2 3 4} {
                incr present [llength [get_cells -quiet [list [format {%s%s_sync_reg_%d_reg[%d]} $prefix $direction $stage $bit]]]]
            }
            if {$present == 0} {
                puts "INFO: \[vcu128_eth1g_status.tcl\] $inst $direction/$bit status synchronizer trimmed (output unused)"
                continue
            }
            foreach stage {1 2 3 4} {
                set name [format {%s%s_sync_reg_%d_reg[%d]} $prefix $direction $stage $bit]
                set cell [get_cells -quiet [list $name]]
                if {[llength $cell]!=1 || [get_property NAME $cell] ne $name ||
                    ![string match FD* [get_property REF_NAME $cell]]} {
                    error "Missing exact1G status FF: $name"
                }
                set clock [get_clocks -quiet -of_objects [get_pins [list $name/C]]]
                if {[llength $clock]!=1} {error "Expected one clock on1G status FF: $name"}
                lappend cells $cell
                lappend clocks [get_property NAME $clock]
            }
            if {[lindex $clocks 1] ne [lindex $clocks 2] ||
                [lindex $clocks 1] ne [lindex $clocks 3]} {
                error "Destination1G status pipeline clocks differ: $direction/$bit"
            }
            set sync [concat [lindex $cells 1] [lindex $cells 2]]
            set_property ASYNC_REG TRUE $sync
            set_property SHREG_EXTRACT NO [concat {*}$cells]
            set source_clock [get_clocks [list [lindex $clocks 0]]]
            set period [get_property PERIOD $source_clock]
            if {$period<=0} {error "Invalid1G source clock period"}
            set_max_delay -datapath_only -from [lindex $cells 0] -to [lindex $cells 1] $period
            foreach stage {1 2 3 4} role {source sync2 sync3 edge} {
                set cell [lindex $cells [expr {$stage-1}]]
                lappend rows [list [get_property NAME $cell] $role \
                    [lindex $clocks [expr {$stage-1}]] [get_property ASYNC_REG $cell]]
            }
        }
    }
    if {[llength $rows] % 4} {error "Incomplete 1G status FF records"}
    puts "ETH1G_STATUS_CDC_PASS inst=$inst [expr {[llength $rows] / 4}] of 3 status synchronizers constrained"
    return $rows
}

set vcu128_eth1g_status_bindings {}
set macs [get_cells -quiet -hier -filter {
    ORIG_REF_NAME == eth_mac_1g_fifo || REF_NAME == eth_mac_1g_fifo}]
if {[llength $macs]} {
    foreach mac $macs {
        set vcu128_eth1g_status_bindings [concat $vcu128_eth1g_status_bindings \
            [vcu128_eth1g_status_cdc [get_property NAME $mac]]]
    }
} else {
    error "No bare1G FIFO MAC found: status CDC constraints were not applied"
}
