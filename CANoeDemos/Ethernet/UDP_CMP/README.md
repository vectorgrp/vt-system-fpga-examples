# Demo Ethernet UDP_CMP

- Version: 1.0

## Changelog

- 1.0: Full build 10.12.2026 (6033 ALMs). The record FIFOs of `eth_cmp` use the portable `eth_cmp_async_fifo` (no vendor primitive).
- 0.1: CMP (Capture Module Protocol) carried in UDP datagrams in the user FPGA of the VT5838, with the demo application of the CMP demo (generator, sink, echo). Full build 08.12.2026 (6038 ALMs = 5 %, setup met in the slow models). CANoe 21 side: CAPL node `UdpCmp` as CMP data sink on a UDP socket. The CANoe configuration was created by renaming the configuration of the [UDP](../UDP/) demo; CANoe 21 opens and compiles it.

## Used projects

- [Ethernet](../../../Projects/Ethernet/) (`eth_mac`, `eth_ip`, `eth_udp`, `eth_cmp`, `eth_udp_cmp_top`)

## Overview

This demo shows CMP (ASAM CMP 1.1) over UDP/IP (CMP specification 6.4.2): the same CMP block `eth_cmp` as in the [CMP](../CMP/) demo, but on the client side of the UDP layer instead of raw Ethernet frames. Every CMP message travels in one UDP datagram (port 4660, at most 1472 bytes, no IP fragmentation). The data sink can be an ordinary UDP socket, so the demo runs in **CANoe 21 or later** (checked with 21.0.85 and 22.0.36) with a CAPL node: no Infrastructure Access Point (VN5601/VN5620), no CMP Tunnel Protocol Decoder and no vCDL are needed, and records of any length are possible.

```
 VT5838 (user FPGA)                                    PC (CANoe 21, data sink)
 +----------------------------------------+  UDP    +----------------------------+
 | eth_mac -> eth_ip -> eth_udp -> adapter|<------->| CAPL node UdpCmp           |
 |   -> eth_cmp, generator / sink / echo  | 4660    | (UdpOpen / UdpSendTo,      |
 | (eth_udp_cmp_top)                      |         |  CMP encode / decode)      |
 +-------------------+--------------------+         +----------------------------+
                     | EtherCAT (VT System): sysvars VTS::VT5838_1::cmp_*, IP_Adr_*
```

- The data sink sends a Data Sink Ready control message (CMP message type 2) to the FPGA at the start and then every second. The FPGA sends records only while it receives it (`cmp_wait_dsr` = 1; watchdog 3 s).
- The sender of the last valid UDP datagram to port 4660 is the destination (MAC, IP, port) of all CMP messages of the FPGA. As long as nothing has been received, the FPGA sends nothing (the messages are discarded). There is no fixed destination in this demo; two VT5838 in one network do not send to each other because only the data sink talks to them.
- The FPGA answers ARP and ping (IP 192.168.100.38, own IP from `IP_Adr_1..4`, MAC 02:56:58:38:00:01 or the MAC of the module).

Demo application (in `eth_udp_cmp_top`, as in the CMP demo): generator (`cmp_tx_ena`, `cmp_tx_cy_us`, `cmp_tx_len`, first 4 payload bytes = record counter, byte n = n mod 256), sink (`cmp_rx_count`, `cmp_rx_first`) and echo (`cmp_echo_ena`).

Differences to the [CMP](../CMP/) demo:

| | CMP (raw) | UDP_CMP |
|---|---|---|
| Transport | Ethernet frames, EtherType 0x99FE | UDP datagrams to port 4660 (IP stack in the FPGA) |
| CANoe | 22 only (VN5601, decoder, vCDL) | 21 and 22 (CAPL UDP socket) |
| Record length in CANoe | fixed 16 bytes | any (the node decodes the CMP messages itself) |
| Largest message | 1500 bytes | 1472 bytes; generator payload at most 1444 bytes (`cmp_tx_len`) |
| Destination | broadcast | sender of the last datagram (the data sink) |
| Frame header decoding | by CANoe (Trace) | by the CAPL node; the datagrams are visible in the Trace/Wireshark as UDP |

### Terms

| Term | Meaning |
|---|---|
| CMP | ASAM Capture Module Protocol: a capture module sends captured data to a data sink; here every CMP message is carried in one UDP datagram |
| Record | One Captured Data Message (timestamp, interface id, payload); several records can share one datagram (accumulation) |
| DSR | Data Sink Ready: control message (CMP message type 2) of the data sink, sent by the node `UdpCmp` once per second; the FPGA sends records only while DSR arrives (watchdog 3 s) |
| Data sink | The receiver of the records: here the CAPL node `UdpCmp` with a UDP socket on the PC; its address is the destination of all messages of the FPGA |
| Sysvar | CANoe system variable; the FPGA ones are `VTS::VT5838_1::cmp_*` and `IP_Adr_*`, the ones of the node are `UdpCmp::*` |

## Requirements

- VT5838 with the user FPGA image `bin/VT5838_dsp_user.vxi`
- Ethernet cable from the RJ45 port of the VT5838 to a network adapter of the PC (1 Gbit/s). The adapter of the PC needs an address in the subnet of the FPGA (default IP of the FPGA 192.168.100.38, so for example 192.168.100.1 / 255.255.255.0); set the same address in `UdpCmp::LocalIp`.
- **CANoe 21 or later** with the VT System (at least CANoe 21; tested with 21.0.85 and, briefly, 22.0.36). No further hardware is needed besides the VT5838, the cable and a network adapter of the PC: no VN5601/VN5620, no CMP Tunnel Protocol Decoder, no vCDL (CMP in UDP is handled by the CAPL node on a normal UDP socket). The [CMP](../CMP/) demo with raw Ethernet frames needs at least CANoe 22 and a VN5601(A)/VN5620(A).
- The configuration is made for CANoe 21. CANoe 22 opens and compiles it, but do not save it there: it could then no longer be opened with CANoe 21.

## CANoe configuration

Files in `CANoe/`:

| File | Content |
|---|---|
| `UDP_CMP.cfg` | Configuration with the CAPL node `UdpCmp`, the system variables and the panel (created from the configuration of the [UDP](../UDP/) demo) |
| `UDP_CMP.vtcfg` | VT System configuration, one VT5838 (`VT5838_1`) with the active values `cmp_dsr`, the counters and the MAC address (100 ms) |
| `.vt-system-moduledescriptions/Moduledescription_5838_UDP-CMP-0.xml` | Module description of the FPGA image (VDID, register layout), generated by `../UDP/CANoe/gen_moddesc.ps1` from `project.xml`, the generated wrapper and the VDID in `bin/VT5838_dsp_user.ufp` |
| `UdpCmp/UdpCmp.can`, `UdpCmp.vsysvar` | CMP data sink and its system variables (`UdpCmp::...`) |
| `Panel/UdpCmpTest.xvp` | Panel: generator and echo, module status, data sink counters, send to module, UDP connection |

Node `UdpCmp`:

- Opens a UDP socket on `UdpCmp::LocalIp`, port 4660. The target is `VTS::VT5838_1::IP_Adr_1..4` (set to 192.168.100.38 at the start; the 8-bit sysvars are signed in CANoe, 192 = -64).
- Sends Data Sink Ready at the start, after 1 s and then every second (`UdpCmp::DsrEnable` = 1; count in `DsrCount`).
- Decodes every received datagram: CMP header (version 1, message type 1), then the Captured Data Messages one after another. Records with VendorId 0x002D are counted (`RxRecords`, `RxBytes`, `RxDatagrams`); `LastLength`, `LastCounter` (first 4 payload bytes, little endian) and `LastHex` (first 16 bytes) describe the last record.
- `UdpCmp::TxRecord` (each change) sends one Transmit Data Message with `UdpCmp::TxLength` payload bytes (byte n = n, default 16) to the module. With `cmp_echo_ena` = 1 the module returns it (`RxRecords` +1).
- Messages longer than 1472 bytes do not exist in this transport; `UdpCmp::TxLength` is limited to 1436.

The module description is generated; CANoe keeps a copy under `C:\ProgramData\Vector\CANoe\<version>\VTSystem\Moduledescriptions` and does not replace it when the file in the configuration folder changes. After changing the module description delete the copy there.

## Run the demo

1. Load the image `bin/VT5838_dsp_user.vxi` (FPGA Manager, mode *test*); CANoe must not hold the EtherCAT bus while the FPGA Manager downloads.
2. Set the IP address of the PC adapter, open `CANoe/UDP_CMP.cfg` in CANoe 21 and set `UdpCmp::LocalIp` (start value 192.168.100.1).
3. Start the measurement. After about 1 s `VTS::VT5838_1::cmp_dsr` = 1 and `UdpCmp::DsrCount` rises. Ping 192.168.100.38 from the PC works.
4. Generator: set `cmp_tx_cy_us` (e.g. 1000) and `cmp_tx_ena` = 1. `UdpCmp::RxRecords` rises by about 1000 per second (several records per datagram with `cmp_accu_ena` = 1: `RxDatagrams` rises more slowly). After `cmp_tx_ena` = 0 and 2 s, `RxRecords` equals `cmp_tx_count`; `cmp_tx_dropped`, `cmp_tx_oversize` and `cmp_rx_frame_err` stay 0. `LastLength` = `cmp_tx_len`.
5. Echo: `cmp_echo_ena` = 1 and change `UdpCmp::TxRecord` once: `cmp_rx_count` and `UdpCmp::TxCount` each +1, the record comes back (`RxRecords` +1, `cmp_rx_first` = 0x03020100).
6. Clear counters: change `cmp_clear` (FPGA) and `UdpCmp::Clear` (node).

## FPGA manager

### System variables

As in the [CMP](../CMP/) demo (`cmp_tx_ena`, `cmp_tx_cy_us`, `cmp_tx_len` (1 ... 1444), `cmp_echo_ena`, `cmp_wait_dsr`, `cmp_accu_ena`, `cmp_accu_to_us`, `cmp_clear`, `cmp_dsr`, `cmp_tx_count`, `cmp_rx_count`, `cmp_rx_first`, `cmp_tx_dropped`, `cmp_tx_oversize`, `cmp_rx_dropped`, `cmp_rx_frame_err`, `mac_47_24`, `mac_23_0`), additionally the own IP address:

| Name | Direction | Bits | Default | Function |
|---|---|---|---|---|
| `IP_Adr_1` ... `IP_Adr_4` | CANoe -> FPGA | 8 each | -64, -88, 100, 38 | own IP (192.168.100.38); all four 0 -> 192.168.100.38. The values are signed in CANoe (192 = -64) |

`cmp_tx_oversize` counts records that do not fit into one datagram (payload > 1444 bytes).

### Settings

- Project: `Ethernet.UDP_CMP` (sub project of the multi module project `Ethernet`), module VT5838, FPGA clock 80 MHz, cycle time 1 ms
- User file: `hdl/UDP_CMP_GN.vhd` (instance `inst_eth_udp_cmp` of `eth_udp_cmp_top`), file list: `hdl/UDP_CMP.qip`
- `g_use_link => false` (the PHY link pin of the VT5838 reads low even with a link, see the [CMP](../CMP/) demo)
- Timing constraints (`quartus/SYN/VT5838_dsp_user.sdc`): clock domain crossings as false paths

```
set_false_path -to   [get_registers {*inst_eth_udp_cmp|s_cdc_*_meta*}]
set_false_path -to   [get_registers {*inst_eth_udp_cmp|*|s_cdc_*_meta*}]
set_false_path -from [get_registers {*inst_eth_udp_cmp|s_cdc_*_hold*}]
set_false_path -from [get_registers {*inst_eth_udp_cmp|*|s_cdc_*_hold*}]
```

- In `quartus/SYN/VT5838_dsp_user.qsf`: `QIP_FILE ../../hdl/UDP_CMP.qip` and `VHDL_FILE ../../hdl/UDP_CMP_GN.vhd`.
