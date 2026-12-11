# Ethernet

- Version: 1.4

## Changelog

- 1.4: The record FIFOs of `eth_cmp` (`eth_cmp_tx_fifo`, `eth_cmp_rx_fifo`) use the new portable dual clock FIFO `eth_cmp_async_fifo` (Gray coded pointers, inferred dual clock RAM, no vendor primitive). `eth_cmp` therefore needs no Intel megafunction any more.
- 1.3: Example top `eth_udp_cmp_top` (MAC -> IP -> UDP -> CMP: CMP messages as UDP payload, one message per datagram, destination = sender of the last datagram); used by the demo `CANoeDemos/Ethernet/UDP_CMP`.
- 1.2: Example top `eth_cmp_top` (MAC -> CMP on raw frames with a demo application); used by the demo `CANoeDemos/Ethernet/CMP`.
- 1.1: CMP (Capture Module Protocol) block `eth_cmp` on the client port of the MAC (raw Ethernet, EtherType 0x99FE), ported from the generic CMP function block.
- 1.0: Layered Ethernet / IP / UDP stack for the VT5838 (GMII, 1000 Mbit/s): MAC, ARP / IPv4 / ICMP echo, UDP, packet buffers and an example top.

## Overview

This project contains VHDL blocks for a layered Ethernet stack. The layers are separate blocks with a common byte stream interface, so that the Ethernet layer can also be used for other protocols than UDP. The following blocks are available:
- Ethernet MAC (`eth_mac`)
- IP layer with ARP, IPv4 and ICMP echo (`eth_ip`)
- UDP layer (`eth_udp`)
- Packet buffers for transmit and receive (`eth_tx_buf`, `eth_rx_buf`)
- Example top that connects all blocks (`eth_udp_top`)
- CMP block for raw Ethernet frames with EtherType 0x99FE (`eth_cmp`, used instead of the IP branch)

```
GMII <-> eth_mac <-> eth_ip <-> eth_udp <-> eth_tx_buf / eth_rx_buf <-> user logic
GMII <-> eth_mac <-> eth_cmp <-> user logic (record FIFOs)
```

`eth_mac` has exactly one client port. The IP branch (`eth_ip`) and the CMP branch (`eth_cmp`) are therefore used either/or; the choice is made at synthesis by the wiring in the top. A demultiplexer would be needed to use both at the same time.

All layers run in the Ethernet clock (125 MHz, one byte per clock). Clock domain crossings to the user clock are only in the buffers (`eth_tx_buf`, `eth_rx_buf`), in the example top (`eth_udp_top`) and in the record FIFOs of `eth_cmp`.

The files are added to a project via the .qip files in the `hdl` folder. A project that needs only a part of the stack adds only the matching .qip file.

| .qip file | Files |
|---|---|
| `eth_mac.qip` | `eth_pkg.vhd`, `eth_mac.vhd` |
| `eth_ip.qip` | `eth_pkg.vhd`, `eth_ip.vhd` |
| `eth_udp.qip` | `eth_pkg.vhd`, `eth_udp.vhd` |
| `eth_buf.qip` | `eth_pkg.vhd`, `eth_rx_buf.vhd`, `eth_tx_buf.vhd` |
| `eth_udp_top.qip` | all files incl. the example top `eth_udp_top.vhd` |
| `eth_cmp.qip` | `eth_pkg.vhd`, `eth_cmp.vhd` and its sub blocks `eth_cmp_*.vhd` |
| `eth_cmp_top.qip` | all files incl. `eth_mac.vhd` and the example top `eth_cmp_top.vhd` (MAC -> CMP) |
| `eth_udp_cmp_top.qip` | all files incl. `eth_mac.vhd`, `eth_ip.vhd`, `eth_udp.vhd` and the example top `eth_udp_cmp_top.vhd` (MAC -> IP -> UDP -> CMP) |

The VHDL files of all blocks have to be compiled with VHDL-2008. `eth_cmp` needs no vendor primitive: the record FIFOs cross the clock domains with the portable `eth_cmp_async_fifo` (Gray coded pointers, inferred dual clock RAM, `g_sync_stages` = 4).

***
***

## Interfaces between the layers

All blocks of the stack use the same stream interfaces. Single ports are used instead of records with modes; only the meta data are records (`eth_pkg`).

### Receive direction (source -> sink, no ready)

The reception cannot be stopped (GMII). The sink has to accept one byte per clock or discard the packet.

- **data:** payload of the layer; the header of the own layer is already removed
- **valid:** `data` is valid
- **last:** last byte of the packet
- **error:** only valid together with `last`: the packet is faulty (FCS, checksum, length), the sink has to discard it
- **meta:** stable from the first `valid` until `last`; contains the sender data of the own layer and of the layers below

A packet is confirmed with `last`. A sink buffers the packet and takes it over only if `error` = '0'.

| Meta record | Fields |
|---|---|
| `t_eth_meta` (MAC) | `dst_mac` (48), `src_mac` (48), `ethertype` (16) |
| `t_ip_meta` (IP) | `eth` (`t_eth_meta`), `src_ip` (32), `dst_ip` (32), `protocol` (8) |
| `t_udp_meta` (UDP) | `ip` (`t_ip_meta`), `src_port` (16), `dst_port` (16) |

### Transmit direction (job + data stream with ready)

Every layer needs the length before the first byte (headers, checksums and padding depend on it). Therefore a transmission has two steps:

1. **Job:** `req_valid`, `req_ready`, `req_meta`, `req_len` (payload bytes of the layer above). The job is accepted with `req_ready`; after that the data phase starts.
2. **Data:** `data`, `valid`, `last`, `ready`. The layer below pulls the bytes with `ready`, the layer above delivers them with `valid`. A layer writes its own header bytes first and then passes through the data of the layer above.

| Meta record | Fields |
|---|---|
| `t_eth_tx_meta` | `dst_mac`, `ethertype` |
| `t_ip_tx_meta` | `dst_ip`, `protocol`, `dst_mac`, `use_dst_mac` |
| `t_udp_tx_meta` | `dst_ip`, `dst_port`, `src_port`, `dst_mac`, `use_dst_mac` |

`use_dst_mac` = '1': `dst_mac` is the destination MAC of the Ethernet frame (the peer cache of `eth_ip` is bypassed). '0': the destination MAC comes from the peer cache, if it knows the destination IP, otherwise the frame is sent to the broadcast MAC.

***
***

## eth_pkg

Package with the types and functions used by all blocks: meta records, EtherTypes (IPv4 0x0800, ARP 0x0806, 0x99FE for the Capture Module Protocol), IP protocol numbers, the default MTU (1500), CRC-32 for the Ethernet FCS, one's complement checksums and ring buffer functions.

***
***

## eth_mac

The MAC works at the GMII of the VT5838.

### Generics

- **My MAC:** own MAC address, used if the base does not supply a valid one (`g_my_mac`)
- **MTU:** maximum IP total length of a frame, at least 46 payload bytes (`g_mtu`); default = 1500, up to 9000 for jumbo frames
- **Promiscuous:** if true, all frames are passed to the client, not only those to the own MAC or broadcast (`g_promiscuous`); default = false

### Input

- **Clock, Reset:** Ethernet clock (125 MHz) and reset
- **MAC Valid, MAC Value:** MAC address of the base; used if valid, not 0 and unicast
- **Rx Clock Enable, Rx DV, Rx ER, Rx Data:** GMII receive signals
- **Tx Clock Enable:** GMII transmit clock enable; clocks without enable are back pressure
- **Tx Request Valid, Tx Request Meta, Tx Request Length:** send job (see above)
- **Tx Data, Tx Valid, Tx Last:** data of the frame

### Output

- **My MAC:** MAC address in use
- **Tx En, Tx ER, Tx Data:** GMII transmit signals
- **Rx Data, Rx Valid, Rx Last, Rx Error, Rx Meta:** received frame (without preamble, header and FCS, padding included); passes the MAC filter
- **Tx Request Ready, Tx Ready:** handshake of the send job and the data
- **Events (1 clock):** Rx frame ok, Rx frame error, Tx frame sent, Tx underrun, Tx request rejected (length 0 or greater than MTU)

### Architecture

- The MAC holds back the last 4 bytes (FCS), so that `last` is on the last payload byte. A frame with a wrong FCS, an Rx error, a wrong length or an oversize frame is reported with `error`.
- At transmission the MAC adds preamble, SFD, padding (frames shorter than 64 bytes) and FCS, and keeps the inter-frame gap.
- An underrun, a `last` too early or a missing `last` aborts the frame with `tx_er` and a wrong FCS.
- The MAC has exactly one client port. A client sees all frames that pass the filter and filters by EtherType itself. If two clients are needed (e.g. IP and a raw protocol), a demultiplexer has to be added.

***
***

## eth_ip

The IP layer answers ARP requests and pings, and carries IPv4 packets.

### Generics

- **My IP:** own IP address, used if the input `My IP` is 0.0.0.0 (`g_my_ip`)
- **MTU:** maximum IP total length (68 to 9000, `g_mtu`); default = 1500. The frame RAM for the ICMP reply has the size `g_mtu` - 24.

### Input

- **Clock, Reset:** Ethernet clock and reset
- **My IP:** own IP address; 0.0.0.0 = `g_my_ip`
- **My MAC:** own MAC address (`My MAC` of `eth_mac`)
- **Peer IP:** 0.0.0.0 = the peer cache learns from all senders; otherwise it learns only from ARP (sender IP) and IPv4 packets (source IP) of this IP and updates the MAC if it changes
- **Rx stream from the MAC:** Data, Valid, Last, Error, Meta (`t_eth_meta`)
- **Tx job and data from the client:** Request Valid, Request Meta (`t_ip_tx_meta`), Request Length, Data, Valid, Last
- **Tx ready from the MAC:** Request Ready, Ready

### Output

- **Rx stream to the client:** payload of the IP packet with `t_ip_meta`
- **Tx job and data to the MAC:** Request Valid, Request Meta (`t_eth_tx_meta`), Request Length, Data, Valid, Last
- **Tx ready to the client:** Request Ready, Ready
- **Peer cache:** Valid, IP, MAC of the one entry
- **Events (1 clock):** ARP request answered, ICMP echo answered (with the sender MAC and IP), fragment dropped, Tx request rejected, Tx underrun
- **Fragment Drop Count:** number of dropped IP fragments
- **Buffer Lock:** the frame RAM for the ICMP reply is in use

### Architecture

- Own packets (ARP reply, ICMP echo reply) have priority over jobs of the client (ARP > ICMP > client).
- IP packets are accepted for the own IP and for 255.255.255.255. The header checksum is checked. Fragmented packets (MF flag or offset not 0) are dropped and counted; they are not reassembled, so senders have to send at most `g_mtu` - 28 bytes of payload.
- ICMP echo requests are answered from a frame RAM. The IP identification is counted together for ICMP and client packets.
- The peer cache has one entry (IP -> MAC) and learns from valid ARP and IPv4 packets. If a job goes to an IP that is not in the cache, the frame goes to the broadcast MAC (no ARP request is sent).
- Packets with other protocols than ICMP are passed to the client.

***
***

## eth_udp

The UDP layer builds and evaluates UDP packets on top of `eth_ip`. It contains no buffers.

### Generics

- **My Port:** own UDP port (`g_my_port`); default = 4660 (x"1234")
- **MTU:** maximum IP total length (68 to 9000, `g_mtu`); default = 1500. The following has to hold: MAC >= IP >= UDP.

### Input

- **Clock, Reset:** Ethernet clock and reset
- **Rx stream from `eth_ip`:** Data, Valid, Last, Error, Meta (`t_ip_meta`)
- **Tx job and data from the client:** Request Valid, Request Meta (`t_udp_tx_meta`), Request Length (UDP payload bytes), Data, Valid, Last
- **Tx ready from `eth_ip`:** Request Ready, Ready

### Output

- **Rx stream to the client:** UDP payload with `t_udp_meta`; only packets to the own port
- **Packet:** pulse when a packet was delivered without error
- **Packet Drop:** pulse when a UDP packet was discarded (diagnostics)
- **Tx job and data to `eth_ip`:** Request Meta (`t_ip_tx_meta`), Request Length (UDP payload + 8), Data (UDP header, then client bytes)
- **Tx ready to the client:** Request Ready, Ready
- **Events (1 clock):** Tx request rejected, Tx underrun

### Architecture

- At reception the UDP checksum is checked (checksum 0 = not used, accepted). A packet with a wrong checksum, with an UDP length greater than the IP payload or smaller than 8 is discarded or reported with `error`. An empty UDP packet delivers no byte, only the pulse `Packet`.
- At transmission the checksum is 0.

***
***

## eth_rx_buf

Receive buffer for packets: it buffers a received packet and takes it over only if it is complete and without error. It is protocol independent and can also be used for other protocols.

### Generics

- **Size:** size of the buffer in bytes (`g_size`); default = 1472. The buffer has to hold the largest packet, because the reception cannot be stopped.

### Input

- **Ethernet Clock, Ethernet Reset:** Ethernet clock domain
- **Rx Data, Rx Valid, Rx Last, Rx Error:** receive stream (e.g. from `eth_udp`)
- **Clock, Reset:** user clock domain
- **Read:** toggle (each change); removes the oldest byte from the buffer

### Output

- **Packet, Drop (Ethernet clock):** pulses for an accepted packet and for a discarded packet (error or no space)
- **Data:** oldest unread byte (0 if the buffer is empty)
- **Valid:** pulse (user clock) per accepted packet
- **Level:** number of bytes in the buffer

### Architecture

- The buffer is a ring buffer in block RAM. The write pointer is in the Ethernet clock domain, the read pointer in the user clock domain. The pointers cross the clock domains with a toggle handshake (acknowledged).
- A packet is taken over only if it fits completely; otherwise it is discarded (the buffer does not hold partial packets).
- Reading and removing one byte per change of `Read`.

***
***

## eth_tx_buf

Transmit buffer: the user logic writes bytes and sends the content as one or more packets. It is protocol independent.

### Generics

- **Size:** size of the buffer in bytes (`g_size`); default = 1472
- **Max Frame:** maximum bytes per send job (`g_max_frame`); for UDP `g_mtu` - 28; default = 1472
- **Param Width:** width of the parameter that is taken over with the send command (`g_param_width`); default = 16 bits (the example top uses 96 bits: port, IP and MAC)

### Input

- **Clock, Reset:** user clock domain
- **Data:** byte to write
- **Write:** toggle (each change); writes `Data` into the buffer
- **Send:** toggle (each change); sends the buffer
- **Send Pulse:** like `Send`, but as a pulse (e.g. for a send cycle)
- **Param:** parameter that is taken over together with the send command
- **Ethernet Clock, Ethernet Reset:** Ethernet clock domain
- **Request Ready, Ready:** handshake of the layer below (send job and data)
- **Abort:** the layer below rejected the job or had an underrun; the buffer is discarded

### Output

- **Level:** number of bytes in the buffer
- **Busy:** a transmission is running
- **Request Valid, Request Length, Param, Data, Valid, Last:** send job and data stream to the layer below
- **Done, Abort (Ethernet clock):** pulses when the buffer was sent or the transmission was aborted

### Architecture

- Bytes written while a transmission runs or when the buffer is full are discarded. A send command with an empty buffer sends nothing.
- If the content does not fit into one frame, the buffer is split into several jobs of at most `Max Frame` bytes (e.g. 3000 bytes = 1472 + 1472 + 56). The buffer is released after the last frame; all frames of one send command use the same parameter.
- The length of the job is known before the first byte. Writing is in the user clock domain, reading in the Ethernet clock domain (block RAM).

***
***

## eth_udp_top

Example top that connects `eth_mac`, `eth_ip`, `eth_udp`, `eth_tx_buf` and `eth_rx_buf` to a byte based UDP interface for the user logic. It is the interface that the demo (`CANoeDemos/Ethernet`) connects to the system variables. Its ports and its behavior correspond to the former, directly coupled UDP stack.

### Generics

- **My IP, My Port, My MAC:** own IP address (used if the input `My IP` is 0), own UDP port, fallback MAC address
- **Def MAC, Def IP, Def Port:** UDP target before the first received UDP packet; default = broadcast, port 4660
- **Tx Buf Size, Rx Buf Size:** size of the transmit and receive buffer in bytes (default 1472)
- **Us Cycles:** user clocks per microsecond (e.g. 80 for 80 MHz)
- **Def Period Us:** send cycle in microseconds if the input `Tx Period Us` is 0 (default 10000)
- **Led Cycles:** afterglow of the LEDs in Ethernet clocks (default 50 ms)
- **MTU:** is passed to `eth_mac`, `eth_ip` and `eth_udp`

### Input

- **Clock, Reset:** user clock (e.g. 80 MHz)
- **My IP:** own IP address; 0.0.0.0 = `g_my_ip`
- **Tx Data, Tx Write, Tx Send:** write a byte into the transmit buffer (each change of `Tx Write`), send the buffer (each change of `Tx Send`)
- **Tx Enable, Tx Period Us:** `Tx Enable` = '1' sends the buffer additionally every `Tx Period Us` microseconds (0 = `g_def_period_us`)
- **Tx Port:** UDP target port of the transmission; 0 = port of the last sender (in fixed mode `g_def_port`)
- **Dst IP, Dst MAC:** fixed send target; `Dst IP` 0.0.0.0 = automatic (target = sender of the last UDP packet); `Dst MAC` 0 = MAC from the peer cache or broadcast
- **Rx Read:** each change removes the oldest byte from the receive buffer
- **Ethernet Clock, Ethernet Reset, MAC Valid, MAC Value, Rx/Tx GMII signals:** connection to the GMII of the base

### Output

- **My MAC:** MAC address in use (user clock)
- **Tx Level, Rx Level:** fill levels of the buffers in bytes
- **Rx Data:** oldest unread byte of the receive buffer
- **Rx Valid:** pulse per accepted packet
- **Tx En, Tx ER, Tx Data:** GMII transmit signals
- **LED Rx, LED Tx, LED Err:** receive, transmit and error indication

### Architecture

- **Send target, automatic mode:** The target is the sender (MAC, IP, port) of the last valid UDP packet to the own port. ARP, ping and UDP to other ports do not change it. Before the first packet the generics `Def *` apply.
- **Send target, fixed mode:** With `Dst IP` /= 0 the data always go to this IP, independent of who sent last. Without a fixed target, several VT5838 in the same network would send to each other. The target IP, the port and the MAC are taken over together with the send command, so a transmission with several frames uses one target.
- **Peer cache filter:** With a fixed target IP, the peer cache of `eth_ip` learns only from packets of this IP, packets of other computers do not overwrite the MAC. As long as the target has not sent anything and `Dst MAC` is 0, the frame goes to the broadcast MAC; set `Dst MAC` for a safe delivery from the beginning.
- **Clock domains:** the layers run in the Ethernet clock. The own IP, the fixed target IP (filter) and the MAC cross with a toggle handshake in the example top, the send parameter and the pointers of the buffers in `eth_tx_buf` / `eth_rx_buf`. The crossing registers are named `s_cdc_*_meta` and `s_cdc_*_hold`; they have to be excluded from the timing analysis with `set_false_path` (see the .sdc file of the demo).
- **LEDs:** `LED Rx` = frame received without error, `LED Tx` = frame sent, `LED Err` = receive error (FCS, Rx error, length) or aborted transmission.

***
***

## eth_cmp

CMP block (Capture Module Protocol, ASAM CMP 1.1) for raw Ethernet frames (EtherType 0x99FE). The block sits at the client port of `eth_mac` and exchanges opaque CMP Vendor Data Messages (Payload Type 0xFF) with a CMP data sink (e.g. CANoe). The application only sees one 32-bit record FIFO per direction, configuration and status in its own clock domain.

The block is ported from the generic CMP function block `cmp_gfb` (VT5838 CMP Generic Function Block). `cmp_gfb` has its own GMII logic; in `eth_cmp` the framing (preamble, FCS, MAC filter, source MAC, padding, inter-frame gap) is done by `eth_mac`.

### Files

| File | Content |
|---|---|
| `eth_cmp.vhd` | top level of the block |
| `eth_cmp_rx_parser.vhd` | CMP parser of the Rx stream, staging, commit / drop, Data Sink Ready detection |
| `eth_cmp_tx_builder.vhd` | CMP frame builder, accumulation, gating by Data Sink Ready |
| `eth_cmp_tx_adapter.vhd` | send job and data stream to the Tx client port of `eth_mac` |
| `eth_cmp_async_fifo.vhd` | portable dual clock FIFO (no vendor primitive) |
| `eth_cmp_tx_fifo.vhd`, `eth_cmp_rx_fifo.vhd` | wrappers around `eth_cmp_async_fifo` (clock domain crossing, Rx with commit gate) |
| `eth_cmp_sync.vhd` | clock domain crossing helpers |
| `eth_cmp_pkg.vhd` | types, record FIFO interface types, CMP constants, record helpers |
| `eth_cmp_cfg_pkg.vhd` | project configuration: FIFO size (`c_eth_cmp_fifo_log2`, default 11 = 2048 DWORDs, at least 9; at least 12 for `g_mtu` = 9000) |
| `eth_cmp_led.vhd` | optional LED helper (not part of `eth_cmp`) |
| `eth_cmp_tx_arb.vhd` | optional Tx arbiter: several record writers share one Tx FIFO (not part of `eth_cmp`) |

### Generics

- **Destination MAC:** destination MAC address of all sent frames (`g_dst_mac`); default = broadcast
- **Vendor Id:** VendorId for the transmit and receive filter (`g_vendor_id`); default = 0x002D
- **Device Id:** CMP DeviceId (`g_device_id`); default = 0x5838
- **Stream Id:** CMP StreamId (`g_stream_id`); default = 0x01
- **MTU:** `g_mtu` of `eth_mac` (`g_mtu`), at least 64; default = 1500. It sets the size of the Rx staging ring and the longest receivable CMP message. Transmitted frames have at most min(`g_mtu`, 1500) bytes payload.
- **Use Link:** `g_use_link`; default = true: a low `i_link_up` clears Data Sink Ready and restarts the watchdog. With false, `i_link_up` is ignored and only the Data Sink Ready timeout ends the permission. Use false where the link input is not usable (the PHY link pin of the VT5838 reads low although the link is up; the `CMP` demo sets false).

The source MAC address is the own MAC address of `eth_mac`; there is no generic for it.

### Input

- **Clock, Reset:** application clock `i_clk` with reset `i_rst` (any width of at least 1 clock; clears both record FIFOs) and Ethernet clock `i_eth_clk` (125 MHz, clock of `eth_mac`) with reset `i_eth_rst` (keeps both record FIFOs). Reset `eth_mac` together with `eth_cmp`.
- **Rx Data, Rx Valid, Rx Last, Rx Error, Rx Meta:** Rx stream of `eth_mac`
- **Tx Request Ready, Tx Ready:** handshake of the send job and the data of `eth_mac`
- **Tx Request Reject, Tx Underrun:** aborts of `eth_mac` (optional)
- **Link Up:** PHY link status (optional; may be asynchronous; evaluated only with `g_use_link` = true)
- **Tx records, Rx records:** record FIFO interface (see below)
- **Wait For Data Sink Ready:** send only while a data sink is ready (default 1)
- **Data Sink Ready Timeout:** watchdog in µs after the last Data Sink Ready (default 3 000 000)
- **Accumulation Enable, Accumulation Timeout:** collect several records in one frame (default on) and flush timeout in µs from the first record (default 1000; 0 = 1000)
- **Max Frame Bytes:** Ethernet payload limit for accumulation (11 bit, clamped to 64 ... 1500, default 1500)
- **Clear Status:** pulse, clears the sticky flags and counters

### Output

- **Tx Request Valid, Tx Request Meta, Tx Request Length, Tx Data, Tx Valid, Tx Last:** send job and data stream to `eth_mac`
- **Tx records, Rx records:** record FIFO interface (see below)
- **Data Sink Ready:** latched Data Sink Ready state
- **Tx Oversize, Rx Overflow:** sticky flags
- **Tx Dropped Count, Tx Oversize Count, Rx Dropped Count, Rx Frame Error Count:** 32 bit saturating counters
- **Events (1 `i_clk` clock):** Tx frame, Rx frame (accepted CMP frame including Data Sink Ready), Rx error

### Record FIFO interface

The records are split per direction (VHDL records cannot mix port directions):

| Type | Direction | Fields |
|---|---|---|
| `t_rec_tx_m2s` | writer -> FIFO | `data[31:0]`, `valid` |
| `t_rec_tx_s2m` | FIFO -> writer | `ready`, `free_dwords` (free Tx FIFO space, conservative) |
| `t_rec_rx_m2s` | FIFO -> reader | `data[31:0]`, `valid`, `available_dwords` (DWORDs of complete records, conservative) |
| `t_rec_rx_s2m` | reader -> FIFO | `ready` |

A record consists of 4 header DWORDs and the payload:

| DWORD | Bits | Content |
|---|---|---|
| 0 | [31:0] | Timestamp[31:0] (ns) |
| 1 | [31:0] | Timestamp[63:32] |
| 2 | [31:0] | InterfaceId |
| 3 | [31:16] | VendorPayloadType |
| 3 | [15:11] | flags (CMP common flags) |
| 3 | [10:0] | PayloadLength in bytes |
| 4 ... N | [31:0] | payload: byte n in [7:0] ... byte n+3 in [31:24]; unused bytes of the last DWORD are 0 |

- A DWORD is transferred at a rising edge of `i_clk` with `valid` = '1' and `ready` = '1'. With `valid` = '1' and `ready` = '0', `valid` and the data have to stay stable.
- Tx: check `free_dwords` >= record length before DWORD 0, then write the complete record. Pauses between DWORDs are allowed.
- Rx: only complete records are visible; `valid` does not drop inside a record.
- The payload is the vendor payload without VendorId and VendorPayloadType; the block sets and checks these two fields.

### Architecture

- **Rx:** The parser takes the Rx stream of `eth_mac` (without Ethernet header and FCS; the MAC filter is already in `eth_mac`). It checks the EtherType (0x99FE) from the meta data, the CMP version and the vendor fields, stores the records of the frame in a staging ring and passes them to the Rx FIFO only at `last` without `error`. A frame with a wrong FCS therefore never becomes visible. The padding of short frames is discarded (Payload Type 0x00).
- **Data Sink Ready:** A Control Message DSR_CTRL_MSG retriggers the watchdog. Sending is allowed while `Wait For Data Sink Ready` = '0' or the watchdog has not expired. Without permission the block discards all records of the Tx FIFO and counts them, so the application never blocks.
- **Tx:** The builder collects the records as Captured Data Messages (Payload Type 0xFF) in a double buffer. With accumulation several records go into one frame; a frame is sent when the next record does not fit under `Max Frame Bytes`, when the timeout has expired or when accumulation is switched off. A record is never split. A record with a payload of more than 1472 bytes is discarded (no segmentation) and counted as oversize. The sequence counter increases by 1 per frame.
- **Send job:** The adapter offers the job (destination MAC, EtherType 0x99FE, length) to `eth_mac` and reads the frame buffer with the back pressure of `eth_mac`. `eth_mac` adds the Ethernet header, padding to 60 bytes, FCS and the inter-frame gap.
- **Clock domains:** The parser, builder and adapter run in the Ethernet clock. The record FIFOs (`eth_cmp_async_fifo`) cross to `i_clk`; configuration and status cross via `eth_cmp_sync`. The crossing registers are named `s_cdc_*_meta` and `s_cdc_*_hold` (same scheme as the other layers); they have to be excluded from the timing analysis with `set_false_path` in the .sdc file of the project that uses the block.
- **Not supported:** Status Messages, segmentation, Timestamp and Deadline of Transmit Data Messages, check of the DeviceId and SEG of a Data Sink Ready message. Transmit Data Messages sent to the broadcast address are accepted.

### Example top eth_cmp_top

`eth_cmp_top` connects `eth_mac` and `eth_cmp` directly on the raw frame (no IP) and adds a small demo application in the user clock: a generator (one record every `i_tx_period_us` µs, `i_tx_len` bytes of payload), a sink (counts the received records) and an echo (sends received records back); generator and echo share the Tx record FIFO via `eth_cmp_tx_arb`. It also does the reset synchronisation for `eth_mac`, the handover of the MAC used to the user clock and the LEDs (`eth_cmp_led`). Generics: `g_my_mac`, `g_dst_mac`, `g_vendor_id`, `g_device_id`, `g_stream_id`, `g_us_cycles` (user clock per µs), `g_mtu`. Ports: see the header comment of the file. Used in the demo `CANoeDemos/Ethernet/CMP`.

### Example top eth_udp_cmp_top

`eth_udp_cmp_top` carries CMP in UDP: `eth_mac` -> `eth_ip` -> `eth_udp` -> adapter -> `eth_cmp`. The adapter presents the client side of `eth_udp` to `eth_cmp` like the client port of `eth_mac` (the UDP payload is the CMP message, the meta data get EtherType 0x99FE). One CMP message goes into one UDP datagram (CMP specification 6.4.2, no IP fragmentation), so `eth_cmp` is instantiated with `g_mtu` = `g_mtu` - 28 (1472 bytes per message; the generator of the demo application writes at most 1444 payload bytes) and `i_max_frame_bytes` = `g_mtu` - 28. The destination of all sent datagrams (MAC, IP, port) is the sender of the last valid UDP datagram to `g_my_port` (for example the Data Sink Ready message of the data sink); as long as there is none, the send jobs of `eth_cmp` are accepted and discarded (they use up sequence numbers, so the first frame to a new data sink does not start at 0). The own IP is `i_my_ip` (0.0.0.0 -> `g_my_ip`). ARP and ping are answered by `eth_ip`. Ports and the demo application (generator, sink, echo, LEDs) as in `eth_cmp_top`, additionally `g_my_ip`, `g_my_port` and `i_my_ip`, without `g_dst_mac`.

### Optional blocks

`eth_cmp_tx_arb` lets several record writers share the Tx FIFO (generic `g_writers`; a writer with the grant keeps it until its record is complete; round robin). `eth_cmp_led` creates LED signals from the event pulses (generics `g_clk_freq_hz`, default 80 MHz, and `g_blink_hz`, default 10).
