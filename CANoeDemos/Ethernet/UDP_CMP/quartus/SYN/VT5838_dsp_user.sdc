# Todo: add custom timing constraints here

# Ethernet/UDP_CMP (eth_udp_cmp_top, instance inst_eth_udp_cmp): clock domain crossings user clock <-> Ethernet clock (125 MHz)
# First synchroniser stages and handshake data registers (eth_udp_cmp_top, eth_cmp, eth_cmp_async_fifo)
set_false_path -to   [get_registers {*inst_eth_udp_cmp|s_cdc_*_meta*}]
set_false_path -to   [get_registers {*inst_eth_udp_cmp|*|s_cdc_*_meta*}]
set_false_path -from [get_registers {*inst_eth_udp_cmp|s_cdc_*_hold*}]
set_false_path -from [get_registers {*inst_eth_udp_cmp|*|s_cdc_*_hold*}]
set_false_path -to   [get_registers {*inst_eth_udp_cmp|*|*|s_cdc_*_meta*}]
set_false_path -from [get_registers {*inst_eth_udp_cmp|*|*|s_cdc_*_hold*}]
