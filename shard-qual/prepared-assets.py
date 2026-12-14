"""Seed the optional assets consumed by the locked Python dependencies."""
import gzip
from importlib.metadata import version
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tomllib

entry = sys.argv[1]
package = {"tokenizer": "tiktoken", "duckdb": "duckdb"}[entry]
locked = next(p["version"] for p in tomllib.loads(Path("uv.lock").read_text())["package"] if p["name"] == package)
if locked != version(package):
    raise ValueError(f"Expected {package} {locked}")
path = (Path("profile-state") / entry).resolve()
path.mkdir(parents=True, exist_ok=True)

if entry == "tokenizer":
    import tiktoken
    os.environ["TIKTOKEN_CACHE_DIR"] = str(path)
    for encoding in ("cl100k_base", "o200k_base"):
        tiktoken.get_encoding(encoding)
else:
    import duckdb
    with duckdb.connect() as db, tempfile.TemporaryDirectory() as temp:
        platform = db.execute("PRAGMA platform").fetchone()[0]
        if platform != "linux_amd64":
            raise ValueError(f"Unexpected DuckDB extension platform {platform}")
        db.execute("SET extension_directory = ?", [str(path)])
        for name in ("httpfs", "delta", "sqlite_scanner", "ducklake"):
            # Fetch over HTTPS before httpfs is available. DuckDB verifies each extension.
            binary = Path(temp) / f"{name}.duckdb_extension"
            archive = binary.with_suffix(".gz")
            url = f"https://extensions.duckdb.org/v{locked}/{platform}/{binary.name}.gz"
            subprocess.run(["curl", "--proto", "=https", "--proto-redir", "=https", "-fsSL", "--retry", "3",
                            "--max-time", "120", "-o", str(archive), url], check=True)
            with gzip.open(archive, "rb") as source, binary.open("wb") as target:
                shutil.copyfileobj(source, target)
            db.execute(f"INSTALL '{binary}'")
            db.execute(f"LOAD {name}")
