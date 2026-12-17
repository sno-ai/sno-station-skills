import copy
from classify import classify
b={"version":"0.3.15","runId":"r-fixture","testId":"t-selected","target":"fixture","preflightSha256":"a"*64,"testSha256":"b"*64,"configSha256":"c"*64,"preflightVerdict":"green","notBefore":100,"notAfter":200}
r={**b,"validateExit":0,"dryRunExit":0,"selectedTestId":"t-selected","runExit":0,"overviewExit":0,"knowledgeExit":0,"overview":{"runId":"r-fixture","startedAt":110,"endedAt":150,"recordedTargets":{"status":"recorded","names":["fixture"]},"aggregateVerdict":"passed","tests":[{"testId":"t-selected","outcome":"passed","steps":[{"stepIndex":0}]}]},"knowledge":{"runId":"r-fixture","kind":"ready","learned":{"changes":[]}}}
count=0
def run(name,expected,edit=lambda b,r:None):
 global count
 x,y=copy.deepcopy(b),copy.deepcopy(r);edit(x,y);a=classify(x,y);assert a['state']==expected,(name,a);assert a['row_pass'] is False;count+=1;print('PASS:',name)
run('native pass is review only','ROW_REVIEW_REQUIRED')
run('missing config binding','HOLD',lambda b,r:b.pop('configSha256'))
run('unapproved preflight','PREFLIGHT_BLOCKED',lambda b,r:b.update(preflightVerdict='red'))
run('validation only is not execution','UNRESOLVED',lambda b,r:r.pop('runExit'))
run('dry run selects wrong test','HOLD',lambda b,r:r.update(selectedTestId='other'))
run('failed validation','PREFLIGHT_BLOCKED',lambda b,r:r.update(validateExit=1))
run('no completed handoff','UNRESOLVED',lambda b,r:r.update(overviewExit=1))
run('knowledge incomplete','UNRESOLVED',lambda b,r:r['knowledge'].update(kind='evidence-incomplete'))
run('knowledge scan incomplete','UNRESOLVED',lambda b,r:r['knowledge']['learned'].update(scanIncomplete=True))
run('stale evidence','HOLD',lambda b,r:r['overview'].update(startedAt=99))
run('wrong native run','HOLD',lambda b,r:r['overview'].update(runId='other'))
run('wrong target','HOLD',lambda b,r:r['overview']['recordedTargets'].update(names=['other']))
run('unknown target','HOLD',lambda b,r:r['overview'].update(recordedTargets={'status':'unknown'}))
run('wrong selected member','HOLD',lambda b,r:r['overview']['tests'][0].update(testId='other'))
run('all skipped is not coverage','UNRESOLVED',lambda b,r:r['overview']['tests'][0].update(outcome='skipped'))
run('no steps','UNRESOLVED',lambda b,r:r['overview']['tests'][0].update(steps=[]))
run('timeout','UNRESOLVED',lambda b,r:r.update(runExit=124))
run('cancelled','UNRESOLVED',lambda b,r:r.update(runExit=130))
run('conflicting process exit','HOLD',lambda b,r:r.update(runExit=1))
def verdict(r,v):r['overview'].update(aggregateVerdict=v);r['overview']['tests'][0].update(outcome=v)
run('healed distinct from pass','HEALED_REVIEW_REQUIRED',lambda b,r:verdict(r,'healed'))
run('completed failure requires triage','RED_TRIAGE_REQUIRED',lambda b,r:(verdict(r,'failed'),r.update(runExit=1)))
run('recorded infrastructure failure','RED_TRIAGE_REQUIRED',lambda b,r:(verdict(r,'failed'),r['overview']['tests'][0].update(infrastructure={'cause':'session-unavailable'}),r.update(runExit=1)))
run('wrong version','HOLD',lambda b,r:b.update(version='0.2.3'))
run('no verdict','UNRESOLVED',lambda b,r:r['overview'].pop('aggregateVerdict'))
run('changed test digest','HOLD',lambda b,r:r.update(testSha256='d'*64))
print('AGENT_QA_SYNTHETIC_CASES_PASS='+str(count))
