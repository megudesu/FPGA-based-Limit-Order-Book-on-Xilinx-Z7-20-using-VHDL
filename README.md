# FPGA LOB

A limit order book replay engine for the Digilent Zybo Z7-20. VHDL in the programmable logic parses packed market events and updates the order book. A bare-metal Cortex-A9 application receives events over UART, stores them in DDR and starts the replay through AXI DMA. A latency recorder captures per-event measurements.

## System architecture

~~~mermaid
flowchart LR
    Host[Host UART sender] -->|Packed events| PS[Zynq Cortex-A9]
    PS -->|Store events| DDR[PS DDR]
    DDR -->|AXI DMA read| Adapter[AXI stream adapter]
    Adapter --> Parser[FeedParserDDR]
    Parser --> Book[OrderBookDDR]
    Book --> Recorder[LatencyRecorder]
    Recorder -->|AXI registers| PS
    PS -->|Latency results over UART| Host
~~~

The parser decodes 16-byte little-endian records. The order book maintains active orders and price-level aggregates within its configured capacity and price range. The recorder exposes measurements to the processor.

## Repository layout

- vivado/ contains the project, VHDL, block design, constraints and testbenches.
- vitis/app/ contains the embedded DDR loader and host UART senders.
- hardware/TradingSystem.xsa contains the matching hardware handoff.
- scripts/ contains build and simulation entry points.
- reference-scripts/ contains historical development scripts.
- VALIDATION.md records build results and limitations.

## Build

Install Vivado and Vitis 2025.1 with Zynq device support and the Digilent Zybo Z7-20 board files.

From the repository root in a Vivado command shell

~~~powershell
vivado -mode batch -source scripts/build_vivado.tcl
vivado -mode batch -source scripts/simulate.tcl
~~~

From a Vitis 2025.1 command shell

~~~powershell
$env:FPGA_LOB_WORKSPACE = 'D:\fl-build'
vitis -s scripts/build_vitis.py
~~~

Use a new short workspace path. The platform and lobster_ddr_loader application are created there. Check the build output for errors. The Vitis script uses the XSA in hardware/.

## Run on the Zybo

~~~mermaid
sequenceDiagram
    participant Host as Host terminal
    participant Board as Zybo / DDR loader
    Host->>Board: Start application in Vitis
    Host->>Board: Packed binary over UART
    Board->>Board: Store in DDR and replay via DMA
    Board-->>Host: Latency records and summary
~~~

1. Connect the Zybo USB-JTAG and USB-UART ports. Program the FPGA using the bitstream from the matching hardware build. Open the generated Vitis workspace and select lobster_ddr_loader.
2. Prepare a packed 16-byte-per-event binary file. The synthetic example is vivado/testdata/message_preprocessed.bin. Close any serial monitor using the same COM port.
3. In a local PowerShell terminal, including a local shell terminal if available in Vitis, change to the sender directory and start the sender. Replace the repository path and COM port with yours.

~~~powershell
Set-Location 'C:\path\to\fpga-lob\vitis\app'
.\send_bin_uart.cmd -PortName COM9 -BinaryPath '..\..\vivado\testdata\message_preprocessed.bin'
~~~

4. While the sender waits for READY, run lobster_ddr_loader on the processor in Vitis. The sender transfers the data and collects the latency results. Use a local shell for the command. The serial terminal cannot execute PowerShell commands.
5. Inspect Latency_FPGA.txt, latency_fpga_events.csv and latency_fpga_summary.txt in the output directory. Specify -OutDir to choose another directory.

The sender also accepts -BinaryPath and -PortName through send_bin_uart.ps1. Verify the board COM port and clock setting before interpreting latency results.

## Validation

Vivado synthesis, implementation, bitstream generation and Vitis application compilation succeeded. The synthetic simulation completed four events with zero errors. Physical board replay remains unverified. Vivado reported PS DDR DQS skew warnings. See VALIDATION.md.
