# The board uses the Vivado XPM implementation of the upstream technology RAMs.
set_property XPM_LIBRARIES {XPM_CDC XPM_FIFO XPM_MEMORY} [current_project]
foreach fs [get_filesets {sources_1 sim_1}] {
  set defs [get_property VERILOG_DEFINE $fs]
  if {"OTPU_XILINX_XPM" ni $defs} {lappend defs OTPU_XILINX_XPM}
  if {"OTPU_HARD_DSP48E2" ni $defs} {lappend defs OTPU_HARD_DSP48E2}
  set_property VERILOG_DEFINE $defs $fs
}
# Keep the register slices in-context. Synthesis can trim unused constant lanes
# and the implementation XDC can assign individual registers to Laguna sites.
foreach ip [get_ips vcu128_*] {
  set_property generate_synth_checkpoint false [get_files [get_property IP_FILE $ip]]
}
