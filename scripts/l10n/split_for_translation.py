#!/usr/bin/env python3
# usage: tr_split.py <xcstrings> <outdir> <chunksize> [--only-missing]
import sys,json,os
xc,out,n=sys.argv[1],sys.argv[2],int(sys.argv[3])
only_missing='--only-missing' in sys.argv
LANGS=['nb','de','fr','es','zh-Hans']
d=json.load(open(xc))['strings']
todo=[]
for k,v in sorted(d.items()):
    if v.get('shouldTranslate') is False: continue
    if not k.strip(): continue
    locs=v.get('localizations',{})
    if only_missing and all(l in locs for l in LANGS): continue
    item={'key':k}
    if v.get('comment'): item['comment']=v['comment']
    todo.append(item)
os.makedirs(out,exist_ok=True)
for i in range(0,len(todo),n):
    json.dump(todo[i:i+n],open(f'{out}/chunk{i//n:03d}.json','w'),ensure_ascii=False,indent=1)
print(len(todo),'keys ->',(len(todo)+n-1)//n,'chunks')
