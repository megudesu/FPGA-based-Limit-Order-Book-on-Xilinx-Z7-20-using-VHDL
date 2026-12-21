"""Run with the Python environment provided by Vitis 2025.1."""
import os
from pathlib import Path
import vitis

root = Path(__file__).resolve().parents[1]
xsa = root / "hardware" / "TradingSystem.xsa"
if not xsa.is_file():
    raise FileNotFoundError(f"Build the Vivado hardware first: {xsa}")
client = vitis.create_client()
try:
    workspace = Path(os.environ.get("FPGA_LOB_WORKSPACE", str(root / "build" / "vitis"))).resolve()
    client.set_workspace(path=str(workspace))
    platform = client.create_platform_component(
        name="trading_platform", hw_design=str(xsa),
        os="standalone", cpu="ps7_cortexa9_0",
        domain_name="standalone_ps7_cortexa9_0", generate_dtb=False)
    platform.get_domain(name="standalone_ps7_cortexa9_0").set_lib("xilffs")
    platform.build()
    app = client.create_app_component(
        name="lobster_ddr_loader",
        platform=str(workspace / "trading_platform" / "export" / "trading_platform" / "trading_platform.xpfm"),
        domain="standalone_ps7_cortexa9_0", template="empty_application")
    app.import_files(from_loc=str(root / "vitis" / "app"),
                     files=["main.c", "lscript.ld"], dest_dir_in_cmp="src")
    app.import_files(from_loc=str(root / "vitis" / "app" / "include"),
                     files=["xilffs_config.h"], dest_dir_in_cmp="src/include")
    app.build()
finally:
    vitis.dispose()


