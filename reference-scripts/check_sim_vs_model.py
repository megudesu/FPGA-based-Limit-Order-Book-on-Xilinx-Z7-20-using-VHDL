# Compare the xsim run of OrderBookDDR (bitmap) + LatencyRecorder with the cycle model.
#   py check_sim_vs_model.py <message.csv> <xsim_latency dir>
import csv, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fsm_latency_model import load, run, stats
msgs = load(sys.argv[1]); d = sys.argv[2]
lat, _, _ = run(msgs, scan='bitmap'); det = run.detail
ev = list(csv.DictReader(open(os.path.join(d, 'sim_events.csv'))))
lg = list(csv.DictReader(open(os.path.join(d, 'sim_log.csv'))))
print(f"messages {len(msgs)}  sim update_done {len(ev)}  recorder log {len(lg)}")
bad_lat = bad_tob = bad_err = bad_log = 0
for i, e in enumerate(ev):
    if int(e['latency_cycles']) != lat[i]: bad_lat += 1; bad_lat <= 5 and print('latency', i, e['latency_cycles'], lat[i])
    err, bb, bbs, ba, bas = det[i]
    if (int(e['best_bid']), int(e['best_bid_size']), int(e['best_ask']), int(e['best_ask_size'])) != (bb, bbs, ba, bas):
        bad_tob += 1; bad_tob <= 5 and print('top-of-book', i, e, det[i])
    if int(e['error']) != err: bad_err += 1; bad_err <= 5 and print('error flag', i, e['error'], err)
for i, r in enumerate(lg):
    if int(r['latency_cycles']) != int(ev[i]['latency_cycles']): bad_log += 1; bad_log <= 5 and print('log', i, r, ev[i])
print(f"mismatches: latency {bad_lat}, top-of-book {bad_tob}, error flag {bad_err}, recorder log vs dbg_latency {bad_log}")
sim = [int(e['latency_cycles']) for e in ev]
print('sim  all events  ', stats(sim))
print('sim  types 1-4   ', stats([c for c, m in zip(sim, msgs) if m[0] in (1, 2, 3, 4)]))
