"""Read-only probe: what does the Harness audit trail record for the 2379 T1-T3 runs?

Uses the harness plugin's own config loader (Keychain token). Never prints the token.
Run from the plugin directory:  uv run python <this file>
"""
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, "scripts")
import requests
from harness_config import HarnessConfig

OUT = Path(__file__).parent / "audit_probe_out"
OUT.mkdir(exist_ok=True)

cfg = HarnessConfig.load()
if not cfg:
    sys.exit("no harness config")

H = {"x-api-key": cfg.api_token, "Content-Type": "application/json"}
ACC = cfg.account_id
ORG, PROJ = "cloudnativeplatform", "reliability_engineering_domain"
PIPE = "ecslauncherprotoapprovaltest"
RUNS = {"T1 dev": "y6rnaaevRPu-fWnY8AeVgA", "T2/T3 prod": "X_6bfeZxSL-N58QAxZskhw"}


def ms(s):
    return int(datetime.fromisoformat(s).replace(tzinfo=timezone.utc).timestamp() * 1000)


# 1. audit events in the window covering T1 (~02:00) through T3 expiry (~02:36)
body = {
    "filterType": "Audit",
    "scopes": [{"accountIdentifier": ACC, "orgIdentifier": ORG, "projectIdentifier": PROJ}],
    "startTime": ms("2026-12-01T01:55:00"),
    "endTime": ms("2026-12-01T02:45:00"),
}
events, page = [], 0
while True:
    r = requests.post(
        f"{cfg.api_base}/audit/api/audits/list",
        params={"accountIdentifier": ACC, "pageIndex": page, "pageSize": 100},
        headers=H, json=body, timeout=60,
    )
    if r.status_code != 200:
        print("audit list failed", r.status_code, r.text[:300])
        break
    d = r.json().get("data", {})
    events += d.get("content", [])
    if d.get("pageIndex", 0) + 1 >= d.get("totalPages", 1):
        break
    page += 1

(OUT / "audit_events.json").write_text(json.dumps(events, indent=1))
print(f"{len(events)} audit events in project, 01:55-02:45 UTC\n")


def when(e):
    return datetime.fromtimestamp(e["timestamp"] / 1000, timezone.utc).strftime("%H:%M:%S")


rows = []
for e in events:
    res = e.get("resource", {})
    ident = res.get("identifier", "")
    if PIPE not in json.dumps(e) and ident != PIPE:
        continue
    who = (e.get("authenticationInfo", {}).get("principal", {}) or {})
    rows.append((e["timestamp"], when(e), e.get("action"), res.get("type"), ident,
                 who.get("type"), who.get("identifier"),
                 (e.get("auditEventData") or {}).get("type"),
                 (e.get("auditEventData") or {}).get("runSequence") or (e.get("auditEventData") or {}).get("planExecutionId", "")))
for row in sorted(rows):
    print(" | ".join(str(x) for x in row[1:]))

print("\nDistinct actions:", sorted({r[2] for r in rows}))

# 2. the approval record (the only place the approver should appear)
print("\n--- approval records ---")
for label, rid in RUNS.items():
    r = requests.get(
        f"{cfg.pipeline_api_base}/approvals/execution/{rid}",
        params={"accountIdentifier": ACC, "orgIdentifier": ORG, "projectIdentifier": PROJ},
        headers=H, timeout=60,
    )
    print(f"{label} ({rid}): HTTP {r.status_code}")
    try:
        (OUT / f"approvals_{rid}.json").write_text(json.dumps(r.json(), indent=1))
        data = r.json().get("data") or []
        for a in data if isinstance(data, list) else [data]:
            print("  status:", a.get("status"), "| type:", a.get("type"),
                  "| activities:", [
                      {"user": (x.get("user") or {}).get("email"), "action": x.get("action"),
                       "at": x.get("approvedAt")}
                      for x in (a.get("details", {}) or {}).get("approvalActivities", a.get("approvalActivities", [])) or []
                  ])
    except Exception as ex:  # noqa: BLE001
        print("  parse error", ex, r.text[:200])
