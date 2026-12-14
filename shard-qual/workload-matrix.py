"""Group scheduled rows that can restore the same optional prepared entries."""
import json
from pathlib import Path
import sys

def entries(row):
    products = {leg["cwd"] for leg in row.get("legs", [])}
    result = ["node"] if row["type"] in ("product", "json") else []
    # Temporal's three timing splits share the pool containing Signals tests.
    # The pinned timing plan assigns chat-agent to Core 1, Playwright to Core 4,
    # and issue summaries to JSON 8. Each uses a token encoding.
    timing_group = (row["type"], row.get("group"))
    core_tokenizer = timing_group in {("core", 1), ("core", 4), ("json", 8)}
    if core_tokenizer or row["type"] == "temporal" or products & {"products/demo", "products/error_tracking", "products/signals"}:
        result.append("tokenizer")
    if "products/managed_warehouse" in products:
        result.append("duckdb")
    return tuple(result)

def matrix(plan, selection):
    include = []
    for wave in selection:
        if wave == "ops":
            include.append(dict(label="ops", indexes=[], entries=[]))
            continue
        if type(wave) is int and wave in range(0, len(plan), 12):
            indexes = list(range(wave, min(wave + 12, len(plan))))
        elif isinstance(wave, list) and 1 <= len(wave) <= 12 and all(
            type(i) is int and 0 <= i < len(plan) for i in wave
        ) and len(set(wave)) == len(wave):
            indexes = wave
        else:
            raise ValueError(f"Invalid wave {wave!r}")
        groups = {}
        for i in indexes:
            groups.setdefault(entries(plan[i]), []).append(i)
        for layers, ids in groups.items():
            label = "-".join([str(indexes[0]), *(layers or ("base",))])
            include.append(dict(label=label, indexes=ids, entries=layers))
    return {"include": include}

if __name__ == "__main__":
    path = Path(__file__).with_name("backend-plan.json")
    print(json.dumps(matrix(json.loads(path.read_text()), json.loads(sys.argv[1])), separators=(",", ":")))
