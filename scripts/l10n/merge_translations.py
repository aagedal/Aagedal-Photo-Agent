#!/usr/bin/env python3
# usage: tr_merge.py <xcstrings> <results-dir>  ; results: chunkNNN.out.json = {key:{lang:text}}
import sys,json,glob,re
xc,rd=sys.argv[1],sys.argv[2]
LANGS=['nb','de','fr','es','zh-Hans']
spec=re.compile(r'%(?:\d+\$)?(?:\.\d+)?((?:ll|l)?[@duf])')
def sig(s):
    out=[];auto=0
    for m in spec.finditer(s.replace('%%','')):
        t=re.sub(r'^%(\d+\$)?[-+ #0]*\d*(\.\d+)?','',m.group(0))
        out.append(t)
    return sorted(out)
doc=json.load(open(xc)); d=doc['strings']
bad=[];n=0
for f in sorted(glob.glob(rd+'/*.out.json')):
    try: res=json.load(open(f))
    except Exception as e: bad.append((f,'JSON',str(e)));continue
    for k,tr in res.items():
        if k not in d: bad.append((f,'unknown key',k));continue
        for l in LANGS:
            t=tr.get(l)
            if not isinstance(t,str) or not t.strip(): bad.append((f,'missing '+l,k));continue
            if sig(t)!=sig(k): bad.append((f,'spec '+l,k+' => '+t));continue
            d[k].setdefault('localizations',{})[l]={'stringUnit':{'state':'translated','value':t}}
            n+=1
json.dump(doc,open(xc,'w'),ensure_ascii=False,indent=2,sort_keys=True,separators=(',',' : '))
print('merged',n,'translations; problems:',len(bad))
for b in bad[:60]: print(' ',b)
