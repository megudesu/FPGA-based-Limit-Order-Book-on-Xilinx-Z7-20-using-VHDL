"""Send a preprocessed packed-event binary file to the Zybo over UART, then
receive the per-event latency log from the PL LatencyRecorder and write
Latency_FPGA.txt (C++-style "<ns>ns" lines for type 1-4 events),
latency_fpga_events.csv and latency_fpga_summary.txt."""
import argparse
import math
import pathlib
import re
import struct
import sys
import time

try:
    import serial
except ImportError:
    raise SystemExit("Install pyserial first: py -m pip install pyserial")

EVENT_BYTES = 16
BLOCK_BYTES = 1024
SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
DEFAULT_BINARY = "message_preprocessed.bin"
FTDI_VID = 0x0403  # Zybo Z7 USB-UART bridge


def find_binary(name):
    """Use the path as given if it exists, otherwise look next to this script."""
    given = pathlib.Path(name)
    if given.is_file():
        return given.resolve()
    beside_script = SCRIPT_DIR / given.name
    if beside_script.is_file():
        return beside_script
    raise FileNotFoundError(f"{name} not found in {pathlib.Path.cwd()} or {SCRIPT_DIR}")


def find_port():
    """Pick the Zybo's COM port when only one FTDI serial port is present."""
    from serial.tools import list_ports
    ports = list(list_ports.comports())
    ftdi = [p for p in ports if p.vid == FTDI_VID]
    if len(ftdi) == 1:
        return ftdi[0].device
    listing = ", ".join(f"{p.device} ({p.description})" for p in ports) or "none"
    raise SystemExit(f"Could not pick the board's COM port automatically; pass it, e.g. COM9. Ports: {listing}")


def read_until_ready(port, timeout_seconds):
    deadline = time.monotonic() + timeout_seconds
    transcript = bytearray()
    while time.monotonic() < deadline:
        chunk = port.read(1)
        if chunk:
            sys.stdout.buffer.write(chunk)
            sys.stdout.buffer.flush()
            transcript.extend(chunk)
            if b"READY\r\n" in transcript or b"READY\n" in transcript:
                return
    raise TimeoutError("Timed out waiting for READY; is the loader running?")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("port", nargs="?", default=None,
                        help="Windows COM port, e.g. COM9 (default: auto-detect the Zybo)")
    parser.add_argument("binary", nargs="?", default=DEFAULT_BINARY,
                        help="packed-event binary (default: message_preprocessed.bin beside this script)")
    parser.add_argument("--baud", type=int, default=115200)
    parser.add_argument("--ready-timeout", type=int, default=120,
                        help="seconds to wait for the Vitis loader READY prompt")
    parser.add_argument("--replay-timeout", type=int, default=300,
                        help="seconds to wait for DMA completion")
    parser.add_argument("--dump-timeout", type=int, default=120,
                        help="seconds to wait for the latency dump")
    parser.add_argument("--clock-mhz", type=float, default=111.111, help="PL clock (FCLK0)")
    parser.add_argument("--out-dir", default=None,
                        help="folder for the latency files (default: next to this script)")
    args = parser.parse_args()

    if args.port and args.port.lower().endswith(".bin"):
        # Allow "send_csv_uart.py file.bin" without a port.
        args.binary, args.port = args.port, None
    try:
        binary_path = find_binary(args.binary)
        payload = binary_path.read_bytes()
        if not payload or len(payload) % EVENT_BYTES:
            raise ValueError("binary input must contain complete 16-byte events")
        if len(payload) // EVENT_BYTES > 65536:
            raise ValueError("binary input exceeds the board capacity of 65536 events")
    except (OSError, ValueError) as exc:
        raise SystemExit(f"Invalid binary input: {exc}") from exc
    event_count = len(payload) // EVENT_BYTES
    print(f"Prepared {event_count} packed events ({len(payload)} bytes) from {binary_path}")
    if args.port is None:
        args.port = find_port()
    print(f"Using {args.port} at {args.baud} baud. Start the loader now if it is not running yet.")

    port = serial.Serial()
    port.port = args.port
    port.baudrate = args.baud
    port.timeout = 0.2
    port.write_timeout = 10
    port.dtr = False
    port.rts = False
    with port:
        # Open the COM port before launching Vitis so its READY prompt is not lost.
        time.sleep(2)
        read_until_ready(port, args.ready_timeout)
        port.write(struct.pack("<I", len(payload)))
        port.flush()

        block_size = BLOCK_BYTES
        for offset in range(0, len(payload), block_size):
            block = payload[offset:offset + block_size]
            port.write(block)
            port.flush()
            ack = port.read(1)
            # Skip a READY line the loader may still have been printing when we started.
            while offset == 0 and ack and ack != b"K" and ack in b"READY\r\n":
                ack = port.read(1)
            if ack != b"K":
                raise RuntimeError(
                    f"No ACK for bytes {offset}-{offset + len(block) - 1}; got {ack!r}"
                )
            if (offset // block_size) % 128 == 0:
                print(f"Sent {min(offset + len(block), len(payload))}/{len(payload)} bytes")

        print("Packed event transfer complete; waiting for DMA completion.")
        transcript = bytearray()
        deadline = time.monotonic() + args.replay_timeout
        while True:
            if time.monotonic() >= deadline:
                raise TimeoutError("Timed out waiting for DMA completion.")
            output = port.read(256)
            if output:
                sys.stdout.buffer.write(output)
                sys.stdout.buffer.flush()
                transcript.extend(output)
                lowered = transcript.lower()
                if b"ddr replay dma complete" in lowered:
                    break
                if b"failed" in lowered or b"invalid event transfer" in lowered:
                    raise RuntimeError("Vitis loader reported an error.")

        # Per-event latency dump: text header, then n little-endian uint16 cycles.
        buf = bytearray(transcript[transcript.lower().index(b"ddr replay dma complete"):])
        n = start = -1
        deadline = time.monotonic() + args.dump_timeout
        while n < 0 or len(buf) < start + 2 * n:
            if time.monotonic() >= deadline:
                raise TimeoutError("Timed out waiting for the latency dump. "
                                   "Was the bitstream with latency_rec_0 programmed?")
            buf += port.read(4096)
            if n < 0:
                if b"LATREC not found" in buf:
                    raise RuntimeError(buf[buf.index(b"LATREC not found"):].split(b"\r")[0].decode())
                m = re.search(rb"LATDUMP (\d+)\r\n", buf)
                if m:
                    n, start = int(m.group(1)), m.end()
                    print(buf[:m.start()].decode("latin-1"))
                    print(f"Receiving {n} event latencies...")
        cycles = [buf[start + 2 * i] | buf[start + 2 * i + 1] << 8 for i in range(n)]
    write_latency_files(cycles, payload, args)


def write_latency_files(cycles, payload, args):
    out_dir = pathlib.Path(args.out_dir) if args.out_dir else SCRIPT_DIR
    out_dir.mkdir(parents=True, exist_ok=True)
    ns_per_cycle = 1000.0 / args.clock_mhz
    names = {1: "submit", 2: "cancel", 3: "delete", 4: "exec_visible", 5: "exec_hidden", 6: "cross", 7: "halt"}
    types = [payload[16 * i + 15] >> 5 if 16 * i + 15 < len(payload) else 0 for i in range(len(cycles))]
    with open(out_dir / "Latency_FPGA.txt", "w") as txt, open(out_dir / "latency_fpga_events.csv", "w") as csv_f:
        csv_f.write("index,lobster_type,latency_cycles,latency_ns\n")
        for i, (c, t) in enumerate(zip(cycles, types)):
            csv_f.write(f"{i},{t},{c},{c * ns_per_cycle:.1f}\n")
            if 1 <= t <= 4:
                txt.write(f"{round(c * ns_per_cycle)}ns\n")

    def stats(v):
        v = sorted(v)
        k = len(v)
        pick = lambda p: v[min(k - 1, max(0, math.ceil(p / 100 * k) - 1))] * ns_per_cycle
        return f"{k:8d} {sum(v) / k * ns_per_cycle:10.1f} {pick(50):10.1f} {pick(95):10.1f} {pick(99):10.1f} {v[-1] * ns_per_cycle:10.1f}"

    groups = {"types 1-4": [c for c, t in zip(cycles, types) if 1 <= t <= 4], "all": cycles}
    for c, t in zip(cycles, types):
        groups.setdefault(names.get(t, f"type{t}"), []).append(c)
    lines = [f"FPGA order-book latency, {len(cycles)} events, clock {args.clock_mhz} MHz ({ns_per_cycle:.3f} ns/cycle)",
             "Latency = cycles from OrderBookDDR accepting the event to update_done (book only).", "",
             f"{'events':<14} {'count':>8} {'avg ns':>10} {'p50 ns':>10} {'p95 ns':>10} {'p99 ns':>10} {'max ns':>10}"]
    lines += [f"{name:<14} {stats(v)}" for name, v in groups.items() if v]
    (out_dir / "latency_fpga_summary.txt").write_text("\n".join(lines) + "\n")
    print("\n" + "\n".join(lines))
    print(f"\nWrote Latency_FPGA.txt, latency_fpga_events.csv and latency_fpga_summary.txt to {out_dir}")

if __name__ == "__main__":
    main()
