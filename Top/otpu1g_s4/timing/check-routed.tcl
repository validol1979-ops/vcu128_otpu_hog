source [file join [file dirname [file normalize [info script]]] timing.tcl]
set s4_timing_out [file join [pwd] signoff]
file mkdir $s4_timing_out
checked_timing $s4_timing_out routed
unset s4_timing_out
