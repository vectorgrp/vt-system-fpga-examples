# Demo Ethernet CMP

- Version: 1.0

## Changelog

- 1.0: Full build 10.12.2026 (4844 ALMs). The record FIFOs of `eth_cmp` use the portable `eth_cmp_async_fifo` (no vendor primitive).
- 0.3: Full build 07.12.2026 (4862 ALMs = 4 %). `CMP_GN.vhd` sets the new generic `g_use_link` of `eth_cmp` to false: the PHY link pin of the VT5838 reads low even with a link, which kept Data Sink Ready cleared. CANoe 22 side changed to the Infrastructure Access Point route (VN5601): CMP Tunnel Protocol Decoder (`CmpSink.tpdconf.yaml`), vCDL `CmpSink.vcdl` with fixed 16 byte records, and `CmpSink.can` as application model on the distributed objects.
- 0.2: Full build 26.11.2026 (4862 ALMs = 4 %, timing met in all four models; the echo start condition is registered in `eth_cmp_top`). CANoe configuration `CANoe/CMP.cfg` with the CAPL node `CmpSink` (CMP data sink on raw Ethernet frames) and the panel `CmpTest`.
- 0.1: CMP (Capture Module Protocol) directly on raw Ethernet frames in the user FPGA of the VT5838, with a small demo application (generator, sink, echo).

## Used projects

- [Ethernet](../../../Projects/Ethernet/) (`eth_mac`, `eth_cmp`, `eth_cmp_top`)

## Overview

This demo shows the CMP block `eth_cmp` (ASAM CMP 1.1) in the user FPGA of the VT5838 (GMII, 1000 Mbit/s). CMP runs directly on raw Ethernet frames (EtherType 0x99FE) on the client port of `eth_mac`; there is no IP and no UDP in this demo. The IP branch (`eth_ip`, see the [UDP](../UDP/) demo) and the CMP branch are either/or at the single client port of `eth_mac`; the choice is made at synthesis in the top.

The FPGA acts as a capture module. A CMP data sink (CANoe) announces itself with Data Sink Ready control messages; the FPGA then sends CMP Vendor Data Messages and receives Transmit Data Messages.

```
 VT5838 (user FPGA)                      VN5601 (IAP)             PC (CANoe 22, data sink)
 +-----------------------------+  0x99FE  +----------+   USB    +----------------------------+
 | eth_mac -> eth_cmp          |<-------->| Infra-   |<-------->| CMP Tunnel Protocol Decoder|
 | generator / sink / echo     | Ethernet | structure|          | vCDL CmpSinkData::EthRaw   |
 | (eth_cmp_top)               |          | Access   |          | CAPL application model     |
 +-------------+---------------+          | Point    |          +----------------------------+
               |                          +----------+
               | EtherCAT (VT System): sysvars VTS::VT5838_1::cmp_tx_ena, cmp_rx_count, ...
```

Demo application (in `eth_cmp_top`, user clock):

- **Generator:** with `cmp_tx_ena` = 1 one record is written every `cmp_tx_cy_us` µs. The record has the module time as timestamp, InterfaceId 1, VendorPayloadType 1 and `cmp_tx_len` bytes of payload (first 4 bytes = record counter, byte n = n mod 256).
- **Sink:** all received records are counted (`cmp_rx_count`); `cmp_rx_first` is the first payload DWORD of the last record.
- **Echo:** with `cmp_echo_ena` = 1 each received record is sent back as a Captured Data Message.

The application can be replaced by own logic on the record FIFO interface of `eth_cmp` (see the README of the [Ethernet](../../../Projects/Ethernet/) project).

### Terms

| Term | Meaning |
|---|---|
| CMP | ASAM Capture Module Protocol: a capture module sends captured data as Ethernet frames (EtherType 0x99FE) to a data sink |
| Record | One Captured Data Message (timestamp, interface id, payload); several records can share one frame (accumulation) |
| DSR | Data Sink Ready: control message of the data sink (here: the CMP Tunnel Protocol Decoder in CANoe, once per second); the FPGA sends records only while DSR arrives (watchdog 3 s) |
| IAP | Infrastructure Access Point: a VN5601(A)/VN5620(A) that carries the raw Ethernet frames into CANoe 22 |
| vCDL, DO | Vector Communication Description Language; distributed object (`CmpSinkData::EthRaw.FromFpga` / `ToFpga`), the interface between the decoder and the CAPL application model |
| Sysvar | CANoe system variable; the FPGA ones are `VTS::VT5838_1::cmp_*`, the ones of the data sink node are `CmpSink::*` |

## Requirements

- VT5838 with the user FPGA image `bin/VT5838_dsp_user.vxi`
- Ethernet cable from the RJ45 port of the VT5838 to the HOST port of a VN5601(A) or VN5620(A) (1 Gbit/s)
- **CANoe 22 or later** with the VT System (at least CANoe 22) and **additional hardware: a VN5601(A) or VN5620(A)** as Infrastructure Access Point. CANoe 22 does not support Windows network adapters as an Ethernet channel, so raw CMP frames reach CANoe only through a VN5601(A)/VN5620(A) used as Infrastructure Access Point (IAP) and the CMP Tunnel Protocol Decoder.

## CANoe configuration

Files in `CANoe/`:

| File | Content |
|---|---|
| `CMP.cfg` | Configuration with the application model `CmpSink`, the data source `CmpSink.vcdl`, the system variables and the panel |
| `CMP.vtcfg` | VT System configuration, one VT5838 (`VT5838_1`) with the active values `cmp_dsr`, the counters and the MAC address (100 ms) |
| `.vt-system-moduledescriptions/Moduledescription_5838_CMP-0.xml` | Module description of the FPGA image (VDID, register layout) |
| `CmpSink/CmpSink.vcdl` | Distributed objects `CmpSinkData::EthRaw.FromFpga` / `ToFpga` (CMP binding, VendorId 45 = 0x002D, VendorPayloadType 1, fixed 16 byte payload) |
| `CmpSink/CmpSink.tpdconf.yaml` | CMP Tunnel Protocol Decoder: device id 0x5838 (22584), stream id 1 (raw Ethernet), interface `CmpSinkRaw` (interface id 1), Data Sink Ready transmission on |
| `CmpSink/CmpSink.can`, `CmpSink.vsysvar` | CMP data sink (application model) and its system variables (`CmpSink::...`) |
| `Panel/CmpTest.xvp` | Panel: generator and echo, module status, data sink counters, send to module |

Setup in CANoe 22:

1. Connect the VN5601 to the PC (driver: Vector Driver Setup) and enable it as USB adapter in the Vector Hardware Manager (IP address, subnet mask, then Deploy). No Ethernet network may be configured on the device.
2. Time synchronization: `Sw Sync Legacy` for the standard PC and the VT System (Hardware Manager, Time Sync Configuration, then Deploy). Do not use "Auto Clock". The VN5601 cannot be configured there.
3. Tunnel Protocol Decoders Configuration: add the Infrastructure Access Point (VN5601, e.g. 192.168.100.2 / 24, active). Import `CmpSink/CmpSink.tpdconf.yaml` (the decoder can only be created through the import dialog).
4. Data source: load `CmpSink/CmpSink.vcdl` (Communication Setup, Data Sources). Application model: add `CmpSink/CmpSink.can` (Communication Setup, Application Models).
5. Set the number of Ethernet channels to 0 (Options) and leave the network "CMP Ethernet" deactivated. The decoder route needs no Ethernet channel, otherwise the measurement start reports "no channel assigned".

The application model `CmpSink` works on the distributed objects and does not see the Ethernet frames:

- The Data Sink Ready control message is sent by the decoder once per second (`enable-data-sink-ready-transmission`). The FPGA sends records only while it receives it (`cmp_wait_dsr` = 1; watchdog 3 s).
- Each received Captured Data Message (record) updates `CmpSinkData::EthRaw.FromFpga`. The node counts records and payload bytes (`RxRecords`, `RxBytes`) and shows length, record counter and the 16 payload bytes of the last record. CANoe decodes the CMP header itself, so there are no frame or sequence counters.
- `CmpSink::TxRecord` (each change) writes one record of 16 bytes (byte n = n) to `CmpSinkData::EthRaw.ToFpga`; the decoder sends it as one Transmit Data Message to the module. With `cmp_echo_ena` = 1 the module returns it, so `RxRecords` increases.
- The CMP binding needs a fixed binary layout, so the payload is fixed to 16 bytes (default of `cmp_tx_len`). Set `cmp_tx_len` = 16; records with another length are dropped by CANoe with a Write window warning ("CMP binding: vendor data message for interface 'CmpSinkRaw' ... dropped: payload length N does not match member size 16"; confirmed 07.12.2026).
- `cmp_wait_dsr` and `cmp_accu_ena` have the default 1 in the module description (added 07.12.2026, verified in CANoe 22: both are 1 after the measurement start). CANoe keeps a copy of the module description in `C:\ProgramData\Vector\CANoe\22 (x64)\VTSystem\Moduledescriptions` and does not replace it when the file in the configuration folder changes: after changing the module description delete the copy there, CANoe copies the file again when the configuration is loaded.

The module description was generated from `project.xml`, the generated wrapper `quartus/HDL/user/vt5838_dsp_user.vhd` and the VDID in `bin/VT5838_dsp_user.ufp` (script `../UDP/CANoe/gen_moddesc.ps1`). It matches the reference descriptions of other, not self-generated images (`CmpPoc`) in header, address notation and format.

## Run the demo

1. Set up CANoe 22 as described above, load the image `bin/VT5838_dsp_user.vxi` (FPGA Manager, mode *test*) and open `CANoe/CMP.cfg`. CANoe must not hold the EtherCAT bus while the FPGA Manager downloads.
2. Start the measurement. After about 1 s `VTS::VT5838_1::cmp_dsr` = 1 (the decoder sends Data Sink Ready once per second). Check `cmp_wait_dsr` = 1, `cmp_accu_ena` = 1 and `cmp_tx_len` = 16; otherwise see the note on the module description above.
3. Generator: set `cmp_tx_cy_us` (e.g. 1000) and `cmp_tx_ena` = 1. `CmpSink::RxRecords` rises by about 1000 per second. After setting `cmp_tx_ena` = 0 and waiting 2 s, `CmpSink::RxRecords` equals `cmp_tx_count`; `cmp_tx_dropped`, `cmp_rx_frame_err` stay 0.
4. Echo: `cmp_echo_ena` = 1 and change `CmpSink::TxRecord` once: `cmp_rx_count` and `CmpSink::TxCount` each rise by 1, the record comes back (`RxRecords` +1, `cmp_rx_first` = 0x03020100).
5. Clear counters: change `cmp_clear` (FPGA counters) and `CmpSink::Clear` (node counters).

The panel `CmpTest` (`CANoe/Panel/CmpTest.xvp`) shows these values and has the switches for generator and echo. The values of the FPGA counters are refreshed every 100 ms, so they lag slightly behind an event.

## FPGA manager

### System variables

| Name | Direction | Bits | Default | Function |
|---|---|---|---|---|
| `cmp_tx_ena` | CANoe -> FPGA | 1 | 0 | 1 = generator writes records cyclically |
| `cmp_tx_cy_us` | CANoe -> FPGA | 32 | 1000 | record cycle in µs; 0 = 1000 µs |
| `cmp_tx_len` | CANoe -> FPGA | 16 | 16 | payload bytes per record, 1 ... 1472 |
| `cmp_echo_ena` | CANoe -> FPGA | 1 | 0 | 1 = send every received record back |
| `cmp_wait_dsr` | CANoe -> FPGA | 1 | 1 | 1 = send only while a data sink is ready |
| `cmp_accu_ena` | CANoe -> FPGA | 1 | 1 | 1 = several records in one frame |
| `cmp_accu_to_us` | CANoe -> FPGA | 32 | 1000 | accumulation timeout in µs; 0 = 1000 µs |
| `cmp_clear` | CANoe -> FPGA | 1 | 0 | each change clears the counters |
| `cmp_dsr` | FPGA -> CANoe | 1 | - | a data sink is ready |
| `cmp_tx_count` | FPGA -> CANoe | 32 | - | records written by the generator |
| `cmp_rx_count` | FPGA -> CANoe | 32 | - | records received |
| `cmp_rx_first` | FPGA -> CANoe | 32 | - | first payload DWORD of the last received record |
| `cmp_tx_dropped` | FPGA -> CANoe | 32 | - | records discarded (no data sink ready) |
| `cmp_tx_oversize` | FPGA -> CANoe | 32 | - | records with more than 1472 bytes payload |
| `cmp_rx_dropped` | FPGA -> CANoe | 32 | - | received records dropped (Rx FIFO full) |
| `cmp_rx_frame_err` | FPGA -> CANoe | 32 | - | received frames with errors (e.g. wrong FCS) |
| `mac_47_24`, `mac_23_0` | FPGA -> CANoe | 32 | - | MAC address used (upper / lower 24 bit) |

### Settings

- Project: `Ethernet.CMP` (sub project of the multi module project `Ethernet`), module VT5838, FPGA clock 80 MHz
- User file: `hdl/CMP_GN.vhd` (instance `inst_eth_cmp` of `eth_cmp_top`), file list: `hdl/CMP.qip`
- Generic `g_use_link => false` of `eth_cmp`: the PHY link pin (`in_phy_link_status`) reads low on the VT5838 even with a link, so a low link input must not clear Data Sink Ready (only the 3 s watchdog does)
- In the timing constraints (`quartus/SYN/VT5838_dsp_user.sdc`) the clock domain crossings are excluded as false paths:

```
set_false_path -to   [get_registers {*inst_eth_cmp|s_cdc_*_meta*}]
set_false_path -to   [get_registers {*inst_eth_cmp|*|s_cdc_*_meta*}]
set_false_path -from [get_registers {*inst_eth_cmp|s_cdc_*_hold*}]
set_false_path -from [get_registers {*inst_eth_cmp|*|s_cdc_*_hold*}]
```
