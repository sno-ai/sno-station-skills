#!/usr/bin/env python3
"""Read-only evidence guard for agent-qa 0.3.15. Never issues a row PASS."""
import json, sys

def classify(binding, receipt):
    # Binding is supplied by the repository's trusted runner, NOT by a run or model.
    def answer(state, reason, bucket=None, owed=None):
        return {"state":state,"reason":reason,"bucket":bucket,"owed_check":owed,"row_pass":False}
    def hold(reason): return answer("HOLD",reason)
    def isstr(s): return isinstance(s,str) and bool(s.strip())
    if not isinstance(binding,dict) or not isinstance(receipt,dict): return hold("invalid receipt or binding")
    for key in ("version","runId","testId","target","preflightSha256","testSha256","configSha256"):
        if not isstr(binding.get(key)): return hold("missing trusted binding: "+key)
    if binding["version"]!="0.3.15": return hold("rederive recipe for installed version")
    for key in ("preflightSha256","testSha256","configSha256"):
        v=binding[key]
        if len(v)!=64 or any(c not in '0123456789abcdef' for c in v): return hold("invalid digest: "+key)
    if binding.get("preflightVerdict")!="green": return answer("PREFLIGHT_BLOCKED","native live checks not all green","environment",binding.get("owedCheck"))
    # Compare the runner's captured identity and digests, not report-supplied identifiers alone.
    for key in ("version","runId","testId","target","preflightSha256","testSha256","configSha256"):
        if receipt.get(key)!=binding[key]: return hold("receipt binding mismatch: "+key)
    if type(receipt.get("validateExit")) is not int or receipt["validateExit"]!=0: return answer("PREFLIGHT_BLOCKED","validation not successful","environment","agent-qa-validation")
    if type(receipt.get("dryRunExit")) is not int or receipt["dryRunExit"]!=0: return answer("PREFLIGHT_BLOCKED","selection not successful","environment","agent-qa-selection")
    if receipt.get("selectedTestId")!=binding["testId"]: return hold("selected test differs from intended test")
    if type(receipt.get("runExit")) is not int: return answer("UNRESOLVED","execution receipt missing","stuck","agent-qa-completed-handoff")
    if receipt.get("runExit")==130 or receipt.get("runExit")==124: return answer("UNRESOLVED","execution cancelled or timed out","stuck","agent-qa-completed-handoff")
    if any(type(receipt.get(k)) is not int or receipt[k]!=0 for k in ("overviewExit","knowledgeExit")):
        return answer("UNRESOLVED","native evidence read missing or failed","stuck","agent-qa-completed-handoff")
    o=receipt.get("overview"); k=receipt.get("knowledge")
    if not isinstance(o,dict) or not isinstance(k,dict): return answer("UNRESOLVED","missing completed native evidence","stuck","agent-qa-completed-handoff")
    if o.get("runId")!=binding["runId"] or k.get("runId")!=binding["runId"]: return hold("native run identity mismatch")
    if k.get("kind")!="ready" or not isinstance(k.get("learned"),dict) or k["learned"].get("scanIncomplete") is True:
        return answer("UNRESOLVED","knowledge evidence incomplete","stuck","agent-qa-evidence-readiness")
    start,end=o.get("startedAt"),o.get("endedAt"); lower,upper=binding.get("notBefore"),binding.get("notAfter")
    if not all(type(v) in (int,float) for v in (start,end,lower,upper)) or not lower<=start<=end<=upper: return hold("run outside approved evidence window")
    target=o.get("recordedTargets")
    if not isinstance(target,dict) or target.get("status")!="recorded" or target.get("names")!=[binding["target"]]: return hold("recorded target missing or different")
    members=o.get("tests")
    if not isinstance(members,list) or len(members)!=1 or not isinstance(members[0],dict) or members[0].get("testId")!=binding["testId"]: return hold("not exactly the bound selected test")
    member=members[0]; verdict=o.get("aggregateVerdict"); outcome=member.get("outcome")
    if verdict not in ("passed","failed","healed","timeout","cancelled") or outcome not in ("passed","failed","healed","timeout","cancelled","skipped"): return answer("UNRESOLVED","no recognized completed verdict","stuck","agent-qa-completed-handoff")
    if outcome=="skipped": return answer("UNRESOLVED","selected test was skipped even if aggregate passed","stuck","agent-qa-selected-member-executed")
    if verdict in ("timeout","cancelled") or outcome in ("timeout","cancelled"): return answer("UNRESOLVED","native timeout or cancellation","stuck","agent-qa-completed-handoff")
    if member.get("infrastructure"):
        return answer("RED_TRIAGE_REQUIRED","recorded infrastructure outcome; inspect native evidence","environment","agent-qa-live-infrastructure")
    if verdict=="failed" or outcome=="failed":
        return answer("RED_TRIAGE_REQUIRED","completed failure: use step evidence to choose source/environment/stuck/harness")
    if receipt["runExit"]!=0: return hold("positive native verdict conflicts with exit")
    if verdict!=outcome: return hold("aggregate and selected verdict differ")
    if not isinstance(member.get("steps"),list) or not member["steps"]: return answer("UNRESOLVED","selected test has no recorded steps","stuck","agent-qa-step-evidence")
    if verdict=="healed": return answer("HEALED_REVIEW_REQUIRED","healed is distinct from clean pass; inspect attempts and compare against original row")
    return answer("ROW_REVIEW_REQUIRED","matched completed native pass; independently verify intended acceptance observable")

if __name__=='__main__':
    if len(sys.argv)!=3: raise SystemExit('usage: classify.py trusted-binding.json runner-receipt.json')
    try:
        with open(sys.argv[1],encoding='utf-8') as f: b=json.load(f)
        with open(sys.argv[2],encoding='utf-8') as f: r=json.load(f)
        result=classify(b,r)
    except (OSError,ValueError) as e: result={"state":"HOLD","reason":"unreadable JSON evidence","row_pass":False}
    print(json.dumps(result,sort_keys=True))
    sys.exit(0 if result['state'] in ('ROW_REVIEW_REQUIRED','HEALED_REVIEW_REQUIRED','RED_TRIAGE_REQUIRED') else 1)
