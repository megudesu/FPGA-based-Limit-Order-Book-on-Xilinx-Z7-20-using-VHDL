# Cycle-level latency model of OrderBookDDR.vhd (see __main__ at the bottom).
# Cycle model of OrderBookDDR.vhd: returns dbg_latency (cycles in non-IDLE states) per event.
import csv, sys
CAP=16384; LEVELS=4096; BASE=2000000; TICK=100; DIV_CYCLES=19
def hash_id(i):
    return ((i & 0x3FFF) ^ ((i >> 14) & 0x3FFF) ^ ((i >> 28) & 0xF)) % CAP
def run(msgs, div_cycles=DIV_CYCLES, scan='linear', bucket=1):
    meta=[0]*CAP; ids=[0]*CAP; qty=[0]*CAP; lvl=[0]*CAP; side=[0]*CAP
    lq=[[0]*LEVELS,[0]*LEVELS]   # [ask(0), bid(1)]
    best={1:-1,0:-1}
    out=[]; probes_max=0; errors=0
    detail=[]
    def tob(err):
        b=best[1]; a=best[0]
        detail.append((err, BASE+b*TICK if b>=0 else 0, lq[1][b] if b>=0 else 0, BASE+a*TICK if a>=0 else 0, lq[0][a] if a>=0 else 0))
    for t,oid,q,p,d in msgs:
        if t not in (1,2,3,4):
            out.append(1); tob(0); continue
        cyc=0
        if t==1:
            cyc+=1                                    # PRICE_RANGE
            if p<BASE or p>BASE+(LEVELS-1)*TICK: out.append(cyc+1); errors+=1; tob(1); continue
            cyc+=1+div_cycles+1                       # DELTA, DIVIDE, MODULO
            delta=p-BASE
            if delta%TICK or q==0: out.append(cyc+1); errors+=1; tob(1); continue
            idx=delta//TICK
            h=hash_id(oid); k=0; tomb=-1; slot=None; dup=False
            while True:
                if k%bucket==0: cyc+=2                # LOOKUP_READ + LOOKUP_CHECK
                m=meta[h]
                if m==1:
                    if ids[h]==oid: dup=True; break
                    if k==CAP-1: slot=tomb if tomb>=0 else None; break
                elif m==0:
                    slot=tomb if tomb>=0 else h; break
                else:
                    if tomb<0: tomb=h
                    if k==CAP-1: slot=h; break
                h=(h+1)%CAP; k+=1
            probes_max=max(probes_max,k)
            if dup or slot is None: out.append(cyc+1); errors+=1; tob(1); continue
            meta[slot]=1; ids[slot]=oid; qty[slot]=q; lvl[slot]=idx; side[slot]=d
            cyc+=3                                    # INSERT, ADD_LEVEL_READ, ADD_LEVEL_WRITE
            lq[d][idx]+=q
            if d==1:
                if best[1]<idx: best[1]=idx
            else:
                if best[0]==-1 or best[0]>idx: best[0]=idx
            out.append(cyc+1); tob(0); continue               # FINISH
        # types 2,3,4
        h=hash_id(oid); k=0; found=None
        while True:
            if k%bucket==0: cyc+=2
            m=meta[h]
            if m==1 and ids[h]==oid: found=h; break
            if m==0 or k==CAP-1: break
            h=(h+1)%CAP; k+=1
        probes_max=max(probes_max,k)
        if found is None: out.append(cyc+1); errors+=1; tob(1); continue
        cyc+=3                                        # REDUCE_LEVEL_READ, CALC, WRITE
        oq=qty[found]; red=oq if t==3 else min(q,oq); s=side[found]; idx=lvl[found]
        before=lq[s][idx]; lq[s][idx]-=red
        if before==red and idx==best[s]:
            if scan=='linear':
                if s==1:
                    j=idx-1
                    while True:
                        if j<0: cyc+=1; best[1]=-1; break
                        cyc+=2
                        if lq[1][j]: best[1]=j; break
                        j-=1
                else:
                    j=idx+1
                    while True:
                        if j>=LEVELS: cyc+=1; best[0]=-1; break
                        cyc+=2
                        if lq[0][j]: best[0]=j; break
                        j+=1
            else:   # occupancy bitmap + priority encoder
                nz=[j for j in range(LEVELS) if lq[s][j]]
                best[s]=(max(nz) if s==1 else min(nz)) if nz else -1
                cyc+= scan if scan!='bitmap' else (5 if nz else 1)   # VHDL: BM_SUMMARY only when the side is empty
        qty[found]=oq-red
        if qty[found]==0: meta[found]=2
        cyc+=3                                        # REDUCE_ORDER, WRITEBACK, FINISH
        out.append(cyc); tob(0)
    run.detail=detail
    return out, probes_max, errors
def load(fn):
    m=[]
    for r in csv.reader(open(fn)):
        if r: m.append((int(r[1]),int(r[2]),int(r[3]),int(r[4]),1 if int(r[5])==1 else 0))
    return m
def stats(v, ns=9.0):
    s=sorted(v); n=len(s)
    pc=lambda p: s[min(n-1,max(0,-(-p*n//100)-1))]
    return 'avg %7.1f ns  p50 %6.0f  p95 %7.0f  p99 %8.0f  max %9.0f'%(sum(s)/n*ns, pc(50)*ns, pc(95)*ns, pc(99)*ns, s[-1]*ns)

if __name__ == '__main__':
    # py fsm_latency_model.py ..\message.csv
    # Cycle model of OrderBookDDR.vhd (matches ILA dbg_latency exactly on captured events).
    # Prints full-run latency for the current FSM and for the proposed fixes, at 111.111 MHz.
    msgs = load(sys.argv[1] if len(sys.argv) > 1 else 'message.csv')
    for name, kw in [('current design', {}),
                     ('A: reciprocal-multiply price->level', dict(div_cycles=2)),
                     ('B: occupancy-bitmap best price', dict(scan=3)),
                     ('A+B', dict(div_cycles=2, scan=3)),
                     ('A+B+C: 4-slot hash buckets (approx)', dict(div_cycles=2, scan=3, bucket=4))]:
        v, pm, e = run(msgs, **kw)
        print('%-38s %s' % (name, stats(v)))
