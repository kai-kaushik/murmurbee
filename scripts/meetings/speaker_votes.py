"""M15, redone 16 Dec: gives each voice in a transcript the name of the person marked as speaking in the call's window
most often while that voice talks. Works per person (the named tile nearest the marker), not per place in the window:
Slack and Meet reorder their tiles, which is why speaker_probe.py's per-place score missed this.

  python3 scripts/meetings/speaker_votes.py <meeting id> ... [--names]

Names are masked unless you pass --names; the probe's files stay on this Mac and are never committed.
"""
import json,sys,re,sqlite3,os,collections
D=os.path.expanduser("~/Library/Application Support/MurmurBee")
MARK=re.compile(r"active_speaker|\bkssMZb\b")
LAB=re.compile(r"^(?:More options for (.+)|Pin (.+) to your main screen|View (.+?)['’]s profile)$")
def load(mid):
    st={}
    for l in open(f"{D}/speaker-probe/{mid}.jsonl"):
        r=json.loads(l)
        if r.get('e')!='look' or not r.get('app'): continue
        if 'full' in r: st=dict(r['full'])
        else:
            for k in (r.get('del') or []): st.pop(k,None)
            st.update(r.get('set') or {})
        yield r['t'],dict(st)
def nm(v):
    m=LAB.match(v[1]); 
    return next((g for g in m.groups() if g),None) if m and 'profile View' not in v[1] else None
con=sqlite3.connect(f"file:{D}/history.sqlite?mode=ro",uri=True)
SHOW='--names' in sys.argv
for mid in map(int,[a for a in sys.argv[1:] if a!='--names']):
    looks=list(load(mid)); names={nm(v) for _,s in looks for v in s.values()}-{None}
    mask={n:n if SHOW else f'name {i}' for i,n in enumerate(sorted(names),1)}
    tr=con.execute("select transcript from meetings where id=?",(mid,)).fetchone()[0]
    L=[(int(m[1] or 0)*3600+int(m[2])*60+int(m[3]),m[4],len(l.split())) for l in tr.splitlines() if (m:=re.match(r"\[(?:(\d+):)?(\d+):(\d+)\] ([^:]+): ",l))]
    def who(t):
        c=[x for x in L if x[0]<=t]
        return c[-1][1] if c and t<=c[-1][0]+c[-1][2]/2.2+1.5 else None
    votes=collections.defaultdict(collections.Counter); read=marked=0
    for t,s in looks:
        at=[(k,nm(v) or (v[1] if v[1] in names else None)) for k,v in s.items()]
        at=[(k,n) for k,n in at if n]
        if not at: continue
        read+=1; on=set()
        for k in [k for k,v in s.items() if MARK.search(v[3])]:
            p=k.split('.')
            while len(p)>1:
                r='.'.join(p); near={n for kk,n in at if kk==r or kk.startswith(r+'.')}
                if near:
                    if len(near)==1: on|=near
                    break
                p.pop()
        if len(on)==1: marked+=1; n=next(iter(on)); votes[who(t)][n]+=1
    print(f"== {mid}: looks {len(looks)}, people readable {read}, exactly one marked {marked}")
    for w in sorted((w for w in votes if w),key=str):
        c=votes[w]; tot=sum(c.values()); n,k=c.most_common(1)[0]
        label=w if SHOW or w.startswith('Speaker ') else 'named voice'
        print(f"   {label:11} -> {mask[n]} {k}/{tot} ({k/tot:.0%})   rest {[v for _,v in c.most_common()[1:]]}")
