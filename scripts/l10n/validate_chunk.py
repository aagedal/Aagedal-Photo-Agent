import sys,json,glob,re
inp=sys.argv[1]; base=inp[:-5]
keys=[i['key'] for i in json.load(open(inp))]
res={}
for f in glob.glob(base+'.out.json')+glob.glob(base+'.part*.out.json'):
    try: res.update(json.load(open(f)))
    except Exception as e: print('INVALID JSON',f,e); sys.exit(1)
spec=re.compile(r'%(?:\d+\$)?(?:\.\d+)?((?:ll|l)?[@duf])')
sig=lambda s: sorted(spec.findall(s.replace('%%','')))
probs=[]
for k in keys:
    if k not in res: probs.append(('MISSING KEY',k)); continue
    for l in ['nb','de','fr','es','zh-Hans']:
        t=res[k].get(l)
        if not isinstance(t,str) or not t.strip(): probs.append(('MISSING '+l,k))
        elif sig(t)!=sig(k): probs.append(('SPECIFIER MISMATCH '+l,k,t))
extra=[k for k in res if k not in set(keys)]
for k in extra: probs.append(('UNKNOWN KEY (typo?)',k))
for p in probs[:80]: print(p)
print('OK' if not probs else f'{len(probs)} problems')
