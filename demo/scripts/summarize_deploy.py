"""Summarizes `sf project deploy validate --json` output: component errors, test failures, coverage."""
import json
import sys

r = json.load(open(sys.argv[1]))
res = r.get("result") or r.get("data") or {}
print(f"deploy id={res.get('id')} status={res.get('status')} success={res.get('success')}")
if r.get("status") != 0 and not res.get("details"):
    print(r.get("message", "")[:3000])
details = res.get("details") or {}
fails = details.get("componentFailures") or []
fails = [fails] if isinstance(fails, dict) else fails
for f in fails:
    print(f"COMPONENT {f.get('componentType')} {f.get('fullName')}:{f.get('lineNumber')} {f.get('problem')}")
rt = details.get("runTestResult") or {}
print(f"tests run={rt.get('numTestsRun')} failures={rt.get('numFailures')}")
tf = rt.get("failures") or []
tf = [tf] if isinstance(tf, dict) else tf
for f in tf:
    print(f"TEST FAIL {f.get('name')}.{f.get('methodName')}: {f.get('message')}\n    {str(f.get('stackTrace'))[:400]}")
cov = rt.get("codeCoverage") or []
cov = [cov] if isinstance(cov, dict) else cov
rows = []
for c in cov:
    total = int(c.get("numLocations") or 0)
    missed = int(c.get("numLocationsNotCovered") or 0)
    if total:
        rows.append((c.get("name"), round(100 * (total - missed) / total, 1), total))
for name, pct, total in sorted(rows, key=lambda x: x[1]):
    print(f"COVERAGE {pct:5.1f}% {name} ({total} lines)")
if rows:
    tot = sum(t for _, _, t in rows)
    cov_lines = sum(p * t / 100 for _, p, t in rows)
    print(f"COVERAGE TOTAL {100 * cov_lines / tot:.1f}%")
warn = rt.get("codeCoverageWarnings") or []
warn = [warn] if isinstance(warn, dict) else warn
for w in warn:
    print("COVERAGE WARNING", w.get("name"), w.get("message"))
