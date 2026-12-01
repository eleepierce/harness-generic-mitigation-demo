import json, sys
sys.path.insert(0, "scripts")
import requests
from harness_config import HarnessConfig
cfg = HarnessConfig.load()
H = {"x-api-key": cfg.api_token}
P = {"accountIdentifier": cfg.account_id, "orgIdentifier": "cloudnativeplatform",
     "projectIdentifier": "reliability_engineering_domain", "renderFullBottomGraph": "true"}
rid = "X_6bfeZxSL-N58QAxZskhw"
r = requests.get(f"{cfg.pipeline_api_base}/pipelines/execution/v2/{rid}", params=P, headers=H, timeout=60)
print("exec v2", r.status_code)
txt = r.text
open(__file__.replace("approval_probe.py", "audit_probe_out/exec_v2.json"), "w").write(txt)
d = r.json().get("data", {})
def walk(o, path=""):
    if isinstance(o, dict):
        for k, v in o.items():
            if "approval" in k.lower():
                print(path + "/" + k, "=>", json.dumps(v)[:400])
            walk(v, path + "/" + k)
    elif isinstance(o, list):
        for i, v in enumerate(o):
            walk(v, f"{path}[{i}]")
walk(d)
