# Clock-domain crossings of otpu_mem_ch_p2 (S4 wide P2: two native streams, otpu_mem_return
# banks, BRAM payload FIFOs). Unmanaged Tcl, scoped to the module (SCOPED_TO_REF otpu_mem_ch_p2,
# PROCESSING_ORDER LATE, implementation only), as otpu_mem_ch.tcl is for otpu_mem_ch.
#
# The rules are those of otpu_mem_ch.tcl (see its header): every crossing gets
# set_max_delay -datapath_only, no clock pair is made asynchronous.
#   - level synchronizers (resets, holds, error bit): one source period;
#   - gray-coded write-accept counters: one source period + set_bus_skew;
#   - every otpu_afifo instance, found by its reference name (P2 has nine specialized return queues: u_order + g_bank[0..1].u_data in each of u_ar, u_a2r, u_xr): its two gray
#     pointers (source period, bus skew = the smaller period) and, for a distributed-RAM FIFO,
#     the RAM outputs read asynchronously in the other clock (destination period). A BRAM FIFO
#     (BRAM=1) reads its RAM synchronously in the read clock (a registered head): the RAM's two
#     ports are in their own clocks and no fabric path crosses through it.
# The instance clocks are taken from the pointer registers themselves, so no clock name of the
# top level is assumed.

set c_clk [get_clocks -quiet -of_objects [get_ports clk]]
set c_ucl [get_clocks -quiet -of_objects [get_ports uclk]]
set c_xcl [get_clocks -quiet -of_objects [get_ports xclk]]
set t_clk [get_property -quiet -min PERIOD $c_clk]
set t_ucl [get_property -quiet -min PERIOD $c_ucl]
set t_xcl [get_property -quiet -min PERIOD $c_xcl]
set k_cu  [expr {min($t_clk, $t_ucl)}]
set k_xu  [expr {min($t_xcl, $t_ucl)}]

proc p2_need {objs what} {
  if {[llength $objs] == 0} {
    puts "CRITICAL WARNING: \[otpu_mem_ch_p2.tcl\] no objects for $what: crossing unconstrained"
  }
  return $objs
}

# ---------------------------------------------------------------- resets, holds, the error bit
set_max_delay -datapath_only -from $c_clk -to [p2_need [get_cells -quiet a_rs1_reg] a_rs1] $t_clk
set_max_delay -datapath_only -from $c_xcl -to [p2_need [get_cells -quiet x_rs1_reg] x_rs1] $t_xcl
set_max_delay -datapath_only -from $c_ucl -to [p2_need [get_cells -quiet a_hs1_reg] a_hs1] $t_ucl
set_max_delay -datapath_only -from $c_ucl -to [p2_need [get_cells -quiet x_hs1_reg] x_hs1] $t_ucl
set_max_delay -datapath_only -from $c_ucl -to [p2_need [get_cells -quiet e_s1_reg] e_s1] $t_ucl

# ---------------------------------------------------------------- write-accept counters (gray)
set_max_delay -datapath_only -from $c_ucl -to [p2_need [get_cells -quiet {g_port[*].a_wacc_s1_reg[*]}] a_wacc] $t_ucl
set_max_delay -datapath_only -from $c_ucl -to [p2_need [get_cells -quiet {g_port[*].x_wacc_s1_reg[*]}] x_wacc] $t_ucl
foreach p {0 1} {
  set_bus_skew -from [get_cells "g_port\[$p\].a_wacc_g_reg\[*\]"] -to [get_cells "g_port\[$p\].a_wacc_s1_reg\[*\]"] $k_cu
  set_bus_skew -from [get_cells "g_port\[$p\].x_wacc_g_reg\[*\]"] -to [get_cells "g_port\[$p\].x_wacc_s1_reg\[*\]"] $k_xu
}

# ---------------------------------------------------------------- every otpu_afifo
set fifos [get_cells -quiet -hierarchical -filter {IS_PRIMITIVE == 0 && (ORIG_REF_NAME =~ otpu_afifo* || REF_NAME =~ otpu_afifo*)}]
puts "INFO: \[otpu_mem_ch_p2.tcl\] [llength $fifos] otpu_afifo instances: $fifos"
if {[llength $fifos] != 9} {
  puts "CRITICAL WARNING: \[otpu_mem_ch_p2.tcl\] expected 9 otpu_afifo instances, found [llength $fifos]"
}
# Scoped (SCOPED_TO_REF) the current instance is one otpu_mem_ch_p2 and get_cells -hierarchical
# returns full paths; the per-FIFO lookups below are relative, so strip the instance prefix.
set p2_ci [current_instance -quiet .]
proc p2_rel {name} {
  global p2_ci
  if {$p2_ci ne "" && [string first "$p2_ci/" $name] == 0} {
    return [string range $name [expr {[string length $p2_ci] + 1}] end]
  }
  return $name
}
foreach full $fifos {
  set f [p2_rel [get_property NAME $full]]
  set wg  [get_cells -quiet "$f/wgray_reg\[*\]"]
  set rg  [get_cells -quiet "$f/rgray_reg\[*\]"]
  set wr1 [p2_need [get_cells -quiet "$f/wgray_r1_reg\[*\]"] "$f wgray_r1"]
  set rw1 [p2_need [get_cells -quiet "$f/rgray_w1_reg\[*\]"] "$f rgray_w1"]
  # Return FIFOs cross from uclk to the consumer. XPM request FIFOs have scoped constraints.
  switch -glob -- $f {
    u_ar/* - u_a2r/*    { set cw $c_ucl; set cr $c_clk }
    u_xr/*              { set cw $c_ucl; set cr $c_xcl }
    default             { set cw {}; set cr {} }
  }
  if {[llength $cw] != 1 || [llength $cr] != 1} {
    puts "CRITICAL WARNING: \[otpu_mem_ch_p2.tcl\] $f: write/read clocks not found ($cw / $cr)"
    continue
  }
  set tw [get_property PERIOD $cw]
  set tr [get_property PERIOD $cr]
  set k  [expr {min($tw, $tr)}]
  # write pointer -> read clock, read pointer -> write clock
  set_max_delay -datapath_only -from $cw -to $wr1 $tw
  set_bus_skew -from [get_cells -quiet "$f/wgray_reg\[*\] $f/wbin_reg\[*\]"] -to $wr1 $k
  set_max_delay -datapath_only -from $cr -to $rw1 $tr
  set_bus_skew -from [get_cells -quiet "$f/rgray_reg\[*\] $f/rbin_reg\[*\]*"] -to $rw1 $k
  # distributed RAM read asynchronously in the read clock (BRAM=0 instances only)
  set lut [get_cells -quiet -hierarchical -filter "NAME =~ [get_property NAME $full]/mem_reg* && PRIMITIVE_TYPE =~ CLB.LUTRAM.*"]
  if {[llength $lut]} {
    set_max_delay -datapath_only -from $cw \
      -through [get_pins -quiet -filter {DIRECTION == OUT && IS_LEAF} -of_objects $lut] -to $cr $tr
  }
}

# ---------------------------------------------------------------- report_cdc waivers
# The distributed order head is valid after pointer synchronization. Limit waivers
# to the original return queues. The five XPM request queues carry their own constraints.
# The XPM payload RAM read port and head_valid run on the destination clock.
# Leave their new endpoints visible to report_cdc during future implementation review.
set p2_src [get_pins -quiet -filter {IS_LEAF && REF_PIN_NAME == CLK} -of_objects [get_cells -quiet -hierarchical -filter {NAME =~ *u_ar/u_order/mem_reg* || NAME =~ *u_a2r/u_order/mem_reg* || NAME =~ *u_xr/u_order/mem_reg*}]]
set p2_ram [get_pins -quiet -filter {IS_LEAF && DIRECTION == IN && REF_PIN_NAME != CLK && REF_PIN_NAME !~ CLKARDCLK* && REF_PIN_NAME !~ CLKBWRCLK*} -of_objects [get_cells -quiet -hierarchical -filter {NAME =~ *g_port*u_oq/mem_reg* || NAME =~ *g_port*u_of/mem_reg* || NAME =~ *g_port*u_tag/mem_reg* || NAME =~ *u_ar/u_order/mem_reg* || NAME =~ *u_a2r/u_order/mem_reg* || NAME =~ *u_xr/u_order/mem_reg* || NAME =~ *u_ar/g_bank*u_data/mem_reg* || NAME =~ *u_a2r/g_bank*u_data/mem_reg* || NAME =~ *u_xr/g_bank*u_data/mem_reg*}]]
set p2_ff  [get_pins -quiet -filter {DIRECTION == IN && REF_PIN_NAME != C} -of_objects [get_cells -quiet {g_port[*].oc_reg[*] g_port[*].oc_v_reg g_port[*].u_oq/wp_reg* g_port[*].u_of/wp_reg* g_port[*].u_tag/wp_reg* run_reg[*] cur_x_reg rm_busy_reg rm_x_reg a_out_reg[*] x_out_reg[*] a2_out_reg[*] a_seq_reg[*] a_nq_reg[*] x_nq_reg[*] a2_nq_reg[*] last2_reg[*] g_xt.x_age_reg[*] g_xt.x_ripe_reg u_ar/u_order/* u_a2r/u_order/* u_xr/u_order/* u_ar/g_bank[*].u_data/rbin_reg* u_ar/g_bank[*].u_data/rgray_reg* u_a2r/g_bank[*].u_data/rbin_reg* u_a2r/g_bank[*].u_data/rgray_reg* u_xr/g_bank[*].u_data/rbin_reg* u_xr/g_bank[*].u_data/rgray_reg* n_rdata_reg[*] n2_rdata_reg[*] n_rvalid_reg n2_rvalid_reg u_xrq/g_ro.head_reg[*] u_xrq/rp_reg[*] u_xrq/g_ro.rv_reg u_xrq/g_ro.wr_reg x_rcnt_reg[*] x_rlane_r_reg[*] x_rfirst_reg}]]
set p2_why "otpu_mem_ch_p2: a distributed-RAM FIFO head (return order queue) read asynchronously in the other clock; read only after its write pointer crossed, not rewritten before the read pointer crossed back; every use qualified by the FIFO's registered not-empty"
if {[llength $p2_src] && [llength $p2_ram]} {
  create_waiver -scoped -type CDC -id {CDC-13} -user "otpu_mem_ch_p2" -description $p2_why -from $p2_src -to $p2_ram
}
if {[llength $p2_src] && [llength $p2_ff]} {
  create_waiver -scoped -type CDC -id {CDC-1} -user "otpu_mem_ch_p2" -description $p2_why -from $p2_src -to $p2_ff
  create_waiver -scoped -type CDC -id {CDC-15} -user "otpu_mem_ch_p2" -description $p2_why -from $p2_src -to $p2_ff
}
