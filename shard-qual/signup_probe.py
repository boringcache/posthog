"""Measure the demo signup call on the replay shard without changing its inputs."""

import json
from contextlib import ExitStack
from functools import wraps
from inspect import getattr_static
from pathlib import Path
from time import perf_counter, process_time
from unittest.mock import patch

import pytest


def measure(name, fn, spans):
    @wraps(fn)
    def timed(*args, **kwargs):
        start, cpu = perf_counter(), process_time()
        try:
            return fn(*args, **kwargs)
        finally:
            spans.append({
                "name": name,
                "wall_s": round(perf_counter() - start, 6),
                "python_process_cpu_s": round(process_time() - cpu, 6),
            })

    return timed


@pytest.hookimpl(hookwrapper=True, tryfirst=True)
def pytest_runtest_call(item):
    if item.nodeid != "posthog/api/test/test_signup_demo.py::TestDemoSignupAPI::test_demo_signup":
        yield
        return

    from products.demo.backend.logic.matrix.manager import MatrixManager

    from products.demo.backend.facade.api import HedgeboxMatrix

    spans = []
    with ExitStack() as stack:
        for owner, names in (
            (MatrixManager, ("run_on_team", "_save_analytics_data", "_wait_for_analytics_data",
                             "_copy_analytics_data_from_master_team", "_sync_postgres_with_clickhouse_data")),
            (HedgeboxMatrix, ("simulate", "demo_data_warehouse_tables_need_saving",
                              "save_demo_data_warehouse_tables", "set_project_up")),
        ):
            for name in names:
                descriptor = getattr_static(owner, name)
                if isinstance(descriptor, (classmethod, staticmethod)):
                    timed = type(descriptor)(measure(name, descriptor.__func__, spans))
                else:
                    timed = measure(name, descriptor, spans)
                stack.enter_context(patch.object(owner, name, timed))
        start, cpu = perf_counter(), process_time()
        try:
            yield
        finally:
            result = {
                "test": item.nodeid,
                "wall_s": round(perf_counter() - start, 6),
                "python_process_cpu_s": round(process_time() - cpu, 6),
                "spans": spans,
            }
            Path("test-results/signup-timings.json").write_text(json.dumps(result, indent=2) + "\n")
