"""Build the reproducible v1 runtime archive. No executable code or credentials."""
import hashlib
import json
from pathlib import Path
import zipfile

root = Path(__file__).resolve().parents[1]
profile = json.loads((root / "Runtime/agent.json").read_text())
if profile.get("version") != 1 or len(profile.get("tools", {})) != 10:
    raise ValueError("Invalid WorkAgent v1 profile")
payload = (json.dumps(profile, sort_keys=True, separators=(",", ":")) + "\n").encode()
target = root / "dist/WorkAgent-v1.zip"
target.parent.mkdir(exist_ok=True)
with zipfile.ZipFile(target, "w") as archive:
    entry = zipfile.ZipInfo("agent.json")
    entry.create_system = 3
    entry.external_attr = 0o100644 << 16
    archive.writestr(entry, payload)
print(hashlib.sha256(target.read_bytes()).hexdigest(), target.name)
