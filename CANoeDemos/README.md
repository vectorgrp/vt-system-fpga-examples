# Demo overview

The demos are examples for the use of the different user FPGA projects. They use the IP blocks from the projects as components. The blocks of the different projects are added to the demos via a .qip file which lists all necessary files. 

## Communication

- demo for the [Communication](../Projects/Communication/) project
- uses [Common Source Files](../Projects/CommonSourceFiles/)
- uses [RAM Two Port](../Projects/RAMTwoPort/)

## CRC Template

- demo for the [CRC Template](../Projects/CRCTemplate/) project
- uses [Common Source Files](../Projects/CommonSourceFiles/)

## Ethernet

- demos for the [Ethernet](../Projects/Ethernet/) project (VT5838), one subfolder per demo
- [UDP](Ethernet/UDP/): UDP/IP stack (at least CANoe 21, no additional hardware), see the [README](Ethernet/UDP/README.md)
- [UDP_CMP](Ethernet/UDP_CMP/): CMP (Capture Module Protocol) in UDP datagrams, data sink as CAPL UDP socket (at least CANoe 21, no VN5601/VN5620 needed, also checked with CANoe 22), see the [README](Ethernet/UDP_CMP/README.md)
- [CMP](Ethernet/CMP/): CMP (Capture Module Protocol) directly on raw Ethernet frames (at least CANoe 22 and a VN5601(A)/VN5620(A) as additional hardware), see the [README](Ethernet/CMP/README.md)

## FIFO

- demo for the [FIFO](../Projects/FIFO/) project
- uses [Common Source Files](../Projects/CommonSourceFiles/)

## Full PWM

- user FPGA project for the VT2848 to enable all 48 channels for PWM measurement and output (measurement channels: 17-48; output channels: 1-32)
- uses [Common Source Files](../Projects/CommonSourceFiles/)
- uses [Measurement](../Projects/Measurement/)
- uses [Phase Accumulator](../Projects/PhaseAccumulator/)

## Incremental Encoder

- demo for the [Incremental Encoder](../Projects/IncrementalEncoder/) project
- uses [Common Source Files](../Projects/CommonSourceFiles/)
- uses [Phase Accumulator](../Projects/PhaseAccumulator/) for the encoder timing

## Measurement

- demo for the [Measurement](../Projects/Measurement/) project
- uses [Common Source Files](../Projects/CommonSourceFiles/)

## Phase Accumulator 

- demo for the [Phase Accumulator](../Projects/PhaseAccumulator/) project
- uses [Common Source Files](../Projects/CommonSourceFiles/)
- uses [RAM Two Port](../Projects/RAMTwoPort/) project for the analog output signals

## RAM Two Port

- demo for the [RAM Two Port](..\Projects\RAMTwoPort) project
- uses [Common Source Files](../Projects/CommonSourceFiles/)

