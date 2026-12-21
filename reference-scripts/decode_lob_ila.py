"""Decode lob_ila captures (CSV files written by lob_ila_capture.tcl).

  py decode_lob_ila.py <capture dir or csv files> [--clock-mhz 111.111] [--message ../message.csv]

sweep_*.csv (one sample per finished event) are merged into lob_ila_events.csv:
one row per LOBSTER event with its FSM path, latency and the top of book after
it, plus avg/p95/p99 latency. Every other capture (event_*.csv, trace_*.csv)
gets a *_decoded.csv copy with state names added.
"""
import argparse
import csv
import math
import pathlib
import re
import sys

STATES = ["CLEAR_MEMORY", "IDLE", "PRICE_RANGE", "PRICE_DELTA", "PRICE_DIVIDE",
          "PRICE_MODULO", "LOOKUP_READ", "LOOKUP_CHECK", "INSERT_WRITE",
          "ADD_LEVEL_READ", "ADD_LEVEL_WRITE", "REDUCE_LEVEL_READ", "REDUCE_CALC",
          "REDUCE_LEVEL_WRITE", "REDUCE_ORDER", "ORDER_WRITEBACK", "BM_SUMMARY",
          "BM_WORD", "BM_BIT", "BM_READ", "FINISH_EVENT", "BM_CAPTURE"]
# Codes 16-19 and 21 are the bitmap best-price states (OrderBookDDR after the
# bitmap change). Captures from the older build used 16-19 for SCAN_BID,
# SCAN_BID_CHECK, SCAN_ASK, SCAN_ASK_CHECK.
TYPES = {1: "submit", 2: "cancel", 3: "delete", 4: "exec_visible",
         5: "exec_hidden", 7: "halt"}
PROBES = ["dma_tvalid", "dma_tready", "adapter_valid", "parser_ready",
          "parsed_valid", "book_ready", "dbg_state", "dbg_state_change",
          "dbg_event_start", "update_done", "event_error", "dbg_event_error",
          "dbg_event_index", "dbg_latency", "dbg_cycle", "dbg_event_type",
          "dbg_event_side", "dbg_order_id", "dbg_quantity", "dbg_price",
          "dbg_level", "dbg_probe_count", "dbg_path", "best_bid", "best_ask"]
# Readable names lob_ila_capture.tcl gives the probes (same order as PROBES).
DISPLAY = ["dma_tvalid", "dma_tready", "adapter_valid", "parser_ready", "parsed_valid",
           "book_ready", "fsm_state", "state_change", "event_start", "event_done",
           "error_pulse", "event_error", "event_index", "latency_cycles", "clk_cycle",
           "event_type", "side_1buy_0sell", "order_id", "quantity", "price", "price_level",
           "hash_probes", "states_visited", "best_bid", "best_ask"]
NET_ALIAS = {"dma_tvalid": "axi_dma_0_m_axis_mm2s_tvalid",
             "dma_tready": "ddr_event_adapter_0_s_axis_tready",
             "adapter_valid": "ddr_event_adapter_0_parser_valid",
             "parser_ready": "FeedParser_0_input_ready",
             "parsed_valid": "FeedParser_0_parsed_valid",
             "book_ready": "OrderBook_0_event_ready"}
SIGNED = {"dbg_level": 16}
IDLE_INDEX = (1 << 20) - 1  # dbg_event_index before the first event


def to_int(text, radix):
    text = text.strip().replace("_", "")
    radix = radix.upper()
    if "HEX" in radix:
        return int(text, 16)
    if "BIN" in radix:
        return int(text, 2)
    if "OCT" in radix:
        return int(text, 8)
    return int(text)


def read_capture(path):
    with open(path, newline="") as f:
        rows = list(csv.reader(f))
    header = [h.strip() for h in rows[0]]
    body = rows[1:]
    radix = ["UNSIGNED"] * len(header)
    if body and body[0] and body[0][0].startswith("Radix"):
        radix = [r.replace("Radix - ", "").strip() for r in body[0]]
        body = body[1:]
    stripped = [re.sub(r"\[[0-9:]+\]$", "", h) for h in header]
    cols = {}
    for name in PROBES:
        shown = DISPLAY[PROBES.index(name)]
        hits = [i for i, h in enumerate(stripped) if h.split("/")[-1] == shown]
        if not hits:
            hits = [i for i, h in enumerate(stripped) if h.endswith("ila_" + name)]
        if not hits and name in NET_ALIAS:
            hits = [i for i, h in enumerate(stripped) if NET_ALIAS[name] in h]
        if not hits:
            hits = [i for i, h in enumerate(stripped) if h.split("/")[-1] == name]
        if not hits:
            # System ILA names its probes .../lob_ila/U0/probe<N>; N is the PROBES index.
            port = f"probe{PROBES.index(name)}"
            hits = [i for i, h in enumerate(stripped) if h.split("/")[-1] == port]
        if len(hits) == 1:
            cols[name] = hits[0]
    samples = []
    for r in body:
        if not r:
            continue
        s = {"_raw": r}
        for name, i in cols.items():
            v = to_int(r[i], radix[i])
            if name in SIGNED and "SIGN" not in radix[i].upper() and v >= 1 << (SIGNED[name] - 1):
                v -= 1 << SIGNED[name]
            s[name] = v
        samples.append(s)
    return header, samples, cols


def path_names(mask):
    return "+".join(STATES[k] for k in range(len(STATES)) if mask >> k & 1)


def pct(values, p):
    v = sorted(values)
    return v[min(len(v) - 1, max(0, math.ceil(p / 100 * len(v)) - 1))]


def load_messages(path):
    if not path or not pathlib.Path(path).exists():
        return None
    with open(path, newline="") as f:
        return [row for row in csv.reader(f) if row]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("inputs", nargs="+")
    ap.add_argument("--clock-mhz", type=float, default=111.111)
    ap.add_argument("--message", default=str(pathlib.Path(__file__).resolve().parent.parent / "message.csv"))
    args = ap.parse_args()

    files = []
    for item in args.inputs:
        p = pathlib.Path(item)
        files += sorted(p.glob("*.csv")) if p.is_dir() else [p]
    files = [f for f in files if not f.stem.endswith("_decoded") and f.name != "lob_ila_events.csv"]
    if not files:
        sys.exit("no capture CSVs found")

    events = {}
    out_dir = files[0].parent
    for f in files:
        header, samples, cols = read_capture(f)
        missing = [n for n in ("dbg_event_index", "dbg_state", "update_done") if n not in cols]
        if missing:
            print(f"{f.name}: skipped, probe columns not found: {missing}")
            continue
        if f.stem.startswith("sweep_"):
            for s in samples:
                if s["update_done"] == 1 and s["dbg_event_index"] != IDLE_INDEX:
                    events[s["dbg_event_index"]] = s
            print(f"{f.name}: {len(samples)} events")
        else:
            out = f.with_name(f.stem + "_decoded.csv")
            with open(out, "w", newline="") as fo:
                w = csv.writer(fo)
                w.writerow(header + ["state_name", "event_type_name", "path_names"])
                for s in samples:
                    w.writerow(s["_raw"] + [STATES[s["dbg_state"]] if s["dbg_state"] < len(STATES) else "?",
                                            TYPES.get(s.get("dbg_event_type", 0), "?"),
                                            path_names(s.get("dbg_path", 0))])
            print(f"{f.name}: {len(samples)} samples -> {out.name}")

    if not events:
        return

    messages = load_messages(args.message)
    ns_per_cycle = 1000.0 / args.clock_mhz
    first, last = min(events), max(events)
    gaps = [i for i in range(first, last + 1) if i not in events]
    mismatches = 0
    out = out_dir / "lob_ila_events.csv"
    with open(out, "w", newline="") as fo:
        w = csv.writer(fo)
        w.writerow(["event_index", "message_row", "type", "side", "order_id", "quantity", "price",
                    "latency_cycles", "latency_ns", "error", "hash_probes", "level",
                    "best_bid", "best_ask", "fsm_path", "matches_message_csv"])
        for i in sorted(events):
            s = events[i]
            match = ""
            if messages and i < len(messages):
                m = messages[i]
                try:
                    ok = int(m[1]) == s["dbg_event_type"]
                    if s["dbg_event_type"] in (1, 2, 3, 4):
                        ok = ok and int(m[2]) == s["dbg_order_id"] and int(m[3]) == s["dbg_quantity"] \
                            and int(m[4]) == s["dbg_price"]
                    match = "yes" if ok else "NO"
                    mismatches += not ok
                except (ValueError, IndexError):
                    match = "?"
            w.writerow([i, i + 1, TYPES.get(s["dbg_event_type"], s["dbg_event_type"]),
                        "buy" if s.get("dbg_event_side") else "sell",
                        s.get("dbg_order_id"), s.get("dbg_quantity"), s.get("dbg_price"),
                        s["dbg_latency"], round(s["dbg_latency"] * ns_per_cycle, 1),
                        s.get("dbg_event_error"), s.get("dbg_probe_count"), s.get("dbg_level"),
                        s.get("best_bid"), s.get("best_ask"), path_names(s.get("dbg_path", 0)), match])

    lat = [events[i]["dbg_latency"] for i in events]
    print(f"\n{len(events)} events (index {first}..{last}), {len(gaps)} missing -> {out}")
    if gaps:
        print(f"  first missing indices: {gaps[:10]}")
    if messages:
        print(f"  rows not matching message.csv: {mismatches}")
    print(f"  errors flagged by the book: {sum(events[i].get('dbg_event_error', 0) for i in events)}")
    print(f"\n{'type':<14}{'count':>8}{'avg ns':>10}{'p95 ns':>10}{'p99 ns':>10}{'max ns':>10}")
    groups = {"all": lat}
    for i, s in events.items():
        groups.setdefault(TYPES.get(s["dbg_event_type"], str(s["dbg_event_type"])), []).append(s["dbg_latency"])
    for name, v in groups.items():
        print(f"{name:<14}{len(v):>8}{sum(v) / len(v) * ns_per_cycle:>10.1f}"
              f"{pct(v, 95) * ns_per_cycle:>10.1f}{pct(v, 99) * ns_per_cycle:>10.1f}{max(v) * ns_per_cycle:>10.1f}")
    print("\nLatency = clock cycles from the book accepting the event (parsed_valid and event_ready)"
          "\nto update_done, i.e. order maintenance + matching inside OrderBookDDR only.")


if __name__ == "__main__":
    main()
