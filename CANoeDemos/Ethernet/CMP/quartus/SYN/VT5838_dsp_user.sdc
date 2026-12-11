# Todo: add custom timing constraints here

# Ethernet/CMP (eth_cmp_top, instance inst_eth_cmp): clock domain crossings user clock <-> Ethernet clock (125 MHz)
# First synchroniser stages and handshake data registers (eth_cmp_top, eth_cmp, eth_cmp_async_fifo)
set_false_path -to   [get_registers {*inst_eth_cmp|s_cdc_*_meta*}]
set_false_path -to   [get_registers {*inst_eth_cmp|*|s_cdc_*_meta*}]
set_false_path -from [get_registers {*inst_eth_cmp|s_cdc_*_hold*}]
set_false_path -from [get_registers {*inst_eth_cmp|*|s_cdc_*_hold*}]
set_false_path -to   [get_registers {*inst_eth_cmp|*|*|s_cdc_*_meta*}]
set_false_path -from [get_registers {*inst_eth_cmp|*|*|s_cdc_*_hold*}]