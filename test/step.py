import json
import sys

import yaml

workflow, job = sys.argv[1], sys.argv[2]
with open(workflow) as f:
    doc = yaml.safe_load(f)
steps = doc["jobs"][job]["steps"]
for step in steps:
    if str(step.get("uses", "")).startswith("v0l/apt-publish@"):
        print(json.dumps(step))
