# Validation

Vivado 2025.1 successfully synthesized, implemented and generated a bitstream and hardware export from a fresh copy. The routed timing report showed WNS 0.516 ns and WHS 0.019 ns, with all user-specified timing constraints met. Bitstream DRC reported zero errors.

Vitis 2025.1 built the platform and lobster_ddr_loader.elf against that export using a short Windows workspace path.

The behavioral replay simulation completed four synthetic events with zero event errors.

Vivado reported critical warnings about negative PS DDR DQS skew settings. These board-specific settings were retained for review against the board configuration. Physical board operation and full market-data replay remain unverified.
