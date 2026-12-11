import os
import signal
import subprocess
import tempfile
from pathlib import Path

# The executable answers only for this fixture's PR and only stops its child.
adapter = """#!/usr/bin/env python3
import json,os,signal,sys
a=sys.argv[1:]
if a==['ci','cancel','old','--workflow','olderbackend']:
    os.kill(int(os.environ['PILOT_CHILD']),signal.SIGTERM)
elif len(a)>3 and a[0]=='ci' and a[2:7]==['list','--repo','boringcache/posthog','--pr','1']:
    rows=[('olderbackend','old','ci-backend.yml'),('current','new','cancel-closed-merge-queue-runs.yml'),('unrelated','unrelated','another.yml')]
    if a[1]=='workflow':
        print(json.dumps([dict(workflow_id=w,run_id=r,workflow_path=p) for w,r,p in rows]))
    elif a[1]=='run':
        print(json.dumps([dict(run_id=r,head_sha=r,created_at='2026-12-01T00:00:0'+str(t)+'Z') for (_,r,_),t in zip(rows,[1,2,0])]))
    else: sys.exit(2)
else:
    open(os.environ['PILOT_UNEXPECTED'],'a').write(repr(a))
    sys.exit(2)
"""
with tempfile.TemporaryDirectory() as temp, subprocess.Popen(['sleep','120']) as child:
    try:
        exe=Path(temp)/'depot'
        exe.write_text(adapter)
        exe.chmod(0o700)
        unexpected=Path(temp)/'unexpected'
        env=dict(os.environ, PATH=temp+os.pathsep+os.environ['PATH'], PILOT_CHILD=str(child.pid),
                 PILOT_UNEXPECTED=str(unexpected), REPO='boringcache/posthog', PR_NUMBER='1',
                 DEPOT_JOB_URL='https://depot.dev/orgs/fixture/workflows/current')
        subprocess.run(['python3','.github/scripts/cancel_superseded_depot_runs.py'],env=env,check=True,timeout=20)
        assert child.wait(timeout=5)==-signal.SIGTERM
        assert not unexpected.exists()
        print('Upstream cancellation stopped the superseded fixture process and issued no other cancellation.')
    finally:
        if child.poll() is None: child.terminate()
