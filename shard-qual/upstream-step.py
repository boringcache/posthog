"""Read a shell command and its execution limits from the pinned workflow."""
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys

import yaml

workflow = yaml.load(Path(".depot/workflows/ci-backend.yml").read_text(), Loader=yaml.BaseLoader)
mode, *args = sys.argv[1:]
if mode == "environment":
    for key, value in workflow["env"].items():
        if "${{" not in value:
            print(f"export {key}={shlex.quote(value)}")
    sys.exit(0)

job, selector = args
if job == "temporal-test-servers":
    action = Path(".depot/actions/temporal-test-servers/action.yml")
    steps = yaml.load(action.read_text(), Loader=yaml.BaseLoader)["runs"]["steps"]
else:
    steps = workflow["jobs"][job]["steps"]
matches = [s for s in steps if selector in (s.get("id"), s.get("name"))]
if len(matches) != 1 or "run" not in matches[0]:
    raise SystemExit(f"Expected one shell step named {selector!r} in {job}")
step = matches[0]
variables = {"person-on-events": "POE_LEG", "compat": "COMPAT", "concurrency": "SPLITS", "group": "GROUP"}
script = re.sub(r"\$\{\{ matrix\.([\w-]+) \}\}", lambda m: "${" + variables[m[1]] + "}", step["run"])
if "${{" in script:
    raise SystemExit(f"Unbound workflow expression in {job}/{selector}")
if mode == "body":
    print(script, end="")
    sys.exit(0)
if mode != "run":
    raise SystemExit(f"Unknown operation: {mode}")

env = os.environ.copy()
for key, value in step.get("env", {}).items():
    if "${{" not in value:
        env[key] = value
    elif key not in env:
        raise SystemExit(f"Missing upstream input {key} for {job}/{selector}")
shell = step.get("shell")
if shell is None:
    command = ["bash", "-e", "-c", script]
elif shell == "bash":
    command = ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", script]
else:
    template = shlex.split(shell)
    if template.count("{0}") != 1:
        raise SystemExit(f"Missing script placeholder in {job}/{selector}: {shell}")
    script_file = Path(os.environ["RUNNER_TEMP"]) / "upstream-command.sh"
    script_file.write_text(script)
    command = [str(script_file) if arg == "{0}" else arg for arg in template]
if "timeout-minutes" in step:
    command = ["timeout", step["timeout-minutes"] + "m", *command]
attempts = 1 + int(step.get("retry", 0))
for attempt in range(1, attempts + 1):
    result = subprocess.run(command, env=env)
    if result.returncode == 0:
        break
    if attempt < attempts:
        print(f"Retrying {selector} (attempt {attempt + 1}/{attempts})", file=sys.stderr, flush=True)
with (Path("test-results") / "upstream-steps.jsonl").open("a") as evidence:
    record = dict(job=job, step=selector, attempts=attempt, timeout_minutes=step.get("timeout-minutes"),
                  retries=int(step.get("retry", 0)), exit_code=result.returncode)
    print(json.dumps(record), file=evidence)
sys.exit(result.returncode if result.returncode >= 0 else 128 - result.returncode)
