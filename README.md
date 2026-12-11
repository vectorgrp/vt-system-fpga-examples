<picture>
<img alt="Vector Logo | VT System" src="Files/Vector_Logo_VT_System_red.svg" width="" style="display: block; margin: 0 auto">
</picture>

# VT System User FPGA examples

This repository contains examples for users of our VT System FPGA modules. 

This repository includes multiple VHDL files for different tasks. These blocks can be included in custom projects. Each block is described in the appropriate README file.

The *projects* folder (table below) includes the VHDL files necessary for the project.

The *CANoe demos* folder (table below) includes a CANoe demo and additional VHDL files used to integrate the source files into the demo.

## Projects

| Name | Current Version | Date | Projects | CANoe Demos | Infos |
|---|:---:|:---:|:---:|:---:|:---:|
| Common Source Files | 1.0 | 2024-07-09 | [Project](/Projects/CommonSourceFiles/) | - |  |
| Communication | 1.0 | 2025-09-30 | [Project](/Projects/Communication/) | [VT2710](/CANoeDemos/Communication/) | I<sup>2</sup>C, SPI, UART |
| CRC Template | 1.0 | 2025-08-27 | [Project](/Projects/CRCTemplate/) | [VT2710](/CANoeDemos/CRCTemplate/) |  |
| Ethernet | 1.4 | 2026-12-11 | [Project](/Projects/Ethernet/) | [VT5838 UDP](/CANoeDemos/Ethernet/UDP/), [VT5838 CMP](/CANoeDemos/Ethernet/CMP/), [VT5838 UDP_CMP](/CANoeDemos/Ethernet/UDP_CMP/) | UDP/IP stack, CMP (Capture Module Protocol) |
| Full PWM | 1.0 | 2024-08-16 | - | [VT2848](/CANoeDemos/FullPWM/) | uses all 48 channels for PWM output & measurement |
| FIFO | 1.0 | 2025-06-17 | [Project](/Projects/FIFO/) | [VT2816](/CANoeDemos/FIFO/) |  |
| Incremental Encoder | 1.2 | 2025-10-23 | [Project](/Projects/IncrementalEncoder/) | [VT2848](/CANoeDemos/IncrementalEncoder/) |  |
| Measurement | 1.1| 2025-08-19 | [Project](/Projects/Measurement/) | [VT5838](/CANoeDemos/Measurement/) |  |
| Phase Accumulator | 1.0 | 2024-07-12 | [Project](/Projects/PhaseAccumulator/) | [VT5838](/CANoeDemos/PhaseAccumulator/) |  |
| RAM Two Port | 1.0 | 2024-07-09 | [Project](/Projects/RAMTwoPort/) | [VT5838](/CANoeDemos/RAMTwoPort/) |  |

## Issues

Bugs, glitches, notes and requests can be specified under [Issues](https://github.com/vectorgrp/vt-system-fpga-examples/issues).

## Changelog

### Version 1.5.0 (2026-12-11)

- added 'Ethernet' project (version 1.4): layered Ethernet / IP / UDP stack and CMP (Capture Module Protocol) block for the VT5838
- added the demos 'UDP', 'CMP' and 'UDP_CMP' for the 'Ethernet' project

### Version 1.4.1 (2025-10-23)

- fixed a timing problem in the phase measurement of the 'Incremental Encoder' project

### Version 1.4.0 (2025-09-30)

- added 'Communication' project & demo
- added 'Phase Difference' measurement to 'Incremental Encoder' project & demo (incremented to version 1.1)

### Version 1.3.0 (2025-08-27)

- added 'CRC Template' (project & demo)

### Version 1.2.1 (2025-08-19)

- fixed a bug in the Freq/DC measurement of the 'Measurement' project
- incremented the 'Measurement' project to version 1.1

### Version 1.2 (2025-06-17)

- added 'FIFO' (project & demo)

### Version 1.1 (2025-01-07)

- added 'Incremental Encoder' (project & demo)
- added .qip files to the 'Projects' folders

### Version 1.0 (2024-09-19)

- creation

