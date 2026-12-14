set s4_timing_root [file join [file dirname [file normalize [info script]]] timing]
source [file join $s4_timing_root timing.tcl]
set s4_timing_out [file join $old_path signoff]
file mkdir $s4_timing_out
checked_timing $s4_timing_out synth
unset s4_timing_root s4_timing_out
