# Todo: add custom timing constraints here

# Ethernet/UDP-Stack (hdl/eth, Instanz inst_eth_udp): Taktbereichswechsel User-Takt <-> Ethernet-Takt (125 MHz)
# Erste Synchronisierstufen und per Toggle-Handshake uebergebene Datenregister (eth_udp_top, eth_mac, eth_rx_buf, eth_tx_buf)
set_false_path -to   [get_registers {*inst_eth_udp|s_cdc_*_meta*}]
set_false_path -to   [get_registers {*inst_eth_udp|*|s_cdc_*_meta*}]
set_false_path -from [get_registers {*inst_eth_udp|s_cdc_*_hold*}]
set_false_path -from [get_registers {*inst_eth_udp|*|s_cdc_*_hold*}]
