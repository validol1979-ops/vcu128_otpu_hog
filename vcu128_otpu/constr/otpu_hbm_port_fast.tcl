# Переходы тактов otpu_hbm_port при AXI_FAST = 1 (AXI-сторона в aclk 400 МГц, остальное в uclk
# 200 МГц). Unmanaged Tcl, SCOPED_TO_REF otpu_hbm_port, только реализация -- как otpu_mem_ch_p2.tcl.
#
# aclk и uclk -- выходы одного MMCM (2:1, фронты совпадают), Vivado по умолчанию анализирует их
# как синхронные. Так и должно остаться для чтения URAM слотов (g_qsync: qa в aclk -> qd в uclk,
# адрес r_rp uclk -> aclk). Асинхронный протокол есть только у FIFO и синхронизаторов ниже: им
# set_max_delay -datapath_only на период источника (указатели Грея: + set_bus_skew), пары тактов
# асинхронными не объявляются.
#   - AR/AW/W/B/CQ use the scoped constraints supplied with xpm_fifo_async.
#   - сброс aclk: g_xclk.xrst_s_reg[0] (из urst), ошибка протокола g_p[*].g_r_fast.xp_s_reg[0];
#   - RAM слотов вне URAM (r_lo/r_hi, распределённая): пишется в aclk, читается в uclk (qd) только
#     после того, как номер слота прошёл u_cq, -- период приёмника.

set c_ucl [get_clocks -quiet -of_objects [get_ports uclk]]
set c_acl [get_clocks -quiet -of_objects [get_ports aclk]]
if {[llength $c_ucl] != 1 || [llength $c_acl] != 1} {
  puts "CRITICAL WARNING: \[otpu_hbm_port_fast.tcl\] clocks uclk/aclk not found ($c_ucl / $c_acl)"
  return
}
set t_ucl [get_property PERIOD $c_ucl]
set t_acl [get_property PERIOD $c_acl]

proc hf_need {objs what} {
  if {[llength $objs] == 0} {
    puts "CRITICAL WARNING: \[otpu_hbm_port_fast.tcl\] no objects for $what: crossing unconstrained"
  }
  return $objs
}

# ---------------------------------------------------------------- синхронизаторы уровня
set_max_delay -datapath_only -from $c_ucl -to [hf_need [get_cells -quiet {g_xclk.xrst_s_reg[0]}] xrst_s] $t_ucl
set xps [get_cells -quiet -hierarchical -filter {NAME =~ *g_r_fast.xp_s_reg[0]}]
if {[llength $xps]} { set_max_delay -datapath_only -from $c_acl -to $xps $t_acl }

# ---------------------------------------------------------------- RAM слотов (не URAM)
# распределённая r_lo/r_hi: запись aclk, асинхронное чтение -> qd (uclk); у BRAM два порта в своих
# тактах, пути через фабрику нет; URAM (g_qsync) -- синхронный путь, не ослабляется
set slot_lut [get_cells -quiet -hierarchical -filter {(NAME =~ *r_lo_reg* || NAME =~ *r_hi_reg*) && PRIMITIVE_TYPE =~ CLB.LUTRAM.*}]
if {[llength $slot_lut]} {
  set_max_delay -datapath_only -from $c_acl \
    -through [get_pins -quiet -filter {DIRECTION == OUT && IS_LEAF} -of_objects $slot_lut] -to $c_ucl $t_ucl
}
