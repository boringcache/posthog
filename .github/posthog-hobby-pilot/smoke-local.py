#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = [
#     "python-digitalocean>=1.17.0",
#     "requests>=2.28.0",
#     "paramiko>=3.0.0",
# ]
# ///
import datetime
import runpy
import shutil
import subprocess
import sys
from types import SimpleNamespace

upstream = runpy.run_path(sys.argv[1])
HobbyTester = upstream["HobbyTester"]


class LocalHobbyTester(HobbyTester):
    def __init__(self):
        self.droplet = SimpleNamespace(ip_address="127.0.0.1")
        self.ssh_private_key = True

    def run_ssh_command(self, command, timeout=60):
        process = subprocess.run(
            ["bash", "-c", command], check=False, text=True, capture_output=True, timeout=timeout
        )
        return {
            "exit_code": process.returncode,
            "stdout": process.stdout,
            "stderr": process.stderr,
        }

    def upload_file(self, local_path, remote_path, timeout=30):
        shutil.copyfile(local_path, remote_path)


tester = LocalHobbyTester()
healthy, health = tester.wait_for_health_check(
    datetime.datetime.now(), timeout_minutes=60, stability_period=60
)
if not healthy:
    print(f"Hobby readiness failed: {health.get('reason')}", flush=True)
    raise SystemExit(1)

print(f"Hobby phase smoke {datetime.datetime.now(datetime.UTC).isoformat()}", flush=True)
passed, result = tester.smoke_test_ingestion()
if not passed:
    print("Hobby ingestion check failed", flush=True)
    raise SystemExit(1)
print(result, flush=True)

for name, check in (
    ("memory-budget", tester.check_memory_budget),
    ("node-image-age", tester.check_node_image_age),
):
    print(f"Hobby phase {name} {datetime.datetime.now(datetime.UTC).isoformat()}", flush=True)
    passed, result = check()
    print(result, flush=True)
    if not passed:
        raise SystemExit(1)
