#!/usr/bin/env python3
# usage: sync_catalog.py "Aagedal Photo Agent/Resources/Localizable.xcstrings" <derivedDataPath>
# Run after an xcodebuild build into <derivedDataPath>; adds new keys from the
# compiler's .stringsdata output and removes keys no longer used.
import sys,subprocess,glob,os,json
xc,dd=sys.argv[1],sys.argv[2]
files=[f for f in glob.glob(dd+'/Build/Intermediates.noindex/Aagedal Photo Agent.build/**/*.stringsdata',recursive=True) if '/Aagedal Photo Agent.build/' in f and 'Tests' not in f]
args=['xcrun','xcstringstool','sync',xc]
for f in files: args+=['--stringsdata',f]
env=dict(os.environ,DEVELOPER_DIR='/Applications/Xcode.app/Contents/Developer')
r=subprocess.run(args,env=env,capture_output=True,text=True)
print(r.stderr[-2000:])
# Drop keys no longer in source and never translate keys without words.
import re
doc=json.load(open(xc)); d=doc['strings']
for k in [k for k,v in d.items() if v.get('extractionState')=='stale']: del d[k]
for k,v in d.items():
    if not re.search('[A-Za-z]{2}',k): v['shouldTranslate']=False
json.dump(doc,open(xc,'w'),ensure_ascii=False,indent=2,sort_keys=True,separators=(',',' : '))
print(len(files),'stringsdata;',len(json.load(open(xc))['strings']),'keys')
