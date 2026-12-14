# Balance the related 400 MHz HBM AXI and 200 MHz memory-controller clocks
# from the same MMCME4 CLKOUT3. Apply to the global clock nets in implementation.
set hbm_clock_buffers [get_cells -quiet {g_hbm_400_clocks.u_bufg_h g_hbm_400_clocks.u_bufg_u}]
if {[llength $hbm_clock_buffers]} {
    set hbm_clock_pins [get_pins -quiet -of_objects $hbm_clock_buffers -filter {REF_PIN_NAME == O}]
    set hbm_clock_nets [get_nets -quiet -of_objects $hbm_clock_pins]
    if {[llength $hbm_clock_nets] != 2} {
        error "Expected two global clock nets for HBM_400, got: $hbm_clock_nets"
    }
    set_property CLOCK_DELAY_GROUP hbm_axi_2to1 $hbm_clock_nets
}
