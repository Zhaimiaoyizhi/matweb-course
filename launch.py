"""Start either independent local application from a Windows console."""
import argparse
import subprocess
import sys
import time
from pathlib import Path

root = Path(__file__).resolve().parent
parser = argparse.ArgumentParser()
parser.add_argument("mode", choices=["live", "sample"])
mode = parser.parse_args().mode
live = mode == "live"
if live and not (root / "live.local.toml").is_file():
    sys.exit("Missing live.local.toml. See README.md.")
backend = ([str(root / ".venv/Scripts/python.exe"), "backend/live.py"] if live else
           ["wsl", "-d", "Ubuntu-22.04", "-e", "bash", "serve.sh"])
frontend = ["node", "node_modules/vite/bin/vite.js", "--mode", mode]
children = []
try:
    children.append(subprocess.Popen(backend, cwd=root))
    children.append(subprocess.Popen(frontend, cwd=root / "frontend"))
    while all(child.poll() is None for child in children):
        time.sleep(0.5)
except KeyboardInterrupt:
    pass
finally:
    for child in children:
        if child.poll() is None:
            child.terminate()
    for child in children:
        child.wait()
