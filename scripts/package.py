"""Build the reproducible v1 runtime archive. No executable code or credentials."""
import hashlib
import json
from pathlib import Path
import zipfile

root = Path(__file__).resolve().parents[1]
profile = json.loads((root / "Runtime/agent.json").read_text())
if profile.get("version") != 1 or len(profile.get("tools", {})) != 10:
    raise ValueError("Invalid WorkAgent v1 profile")
skill = root / "skills/workos-control/SKILL.md"
source = skill.read_text(encoding="utf-8")
front, separator, body = source.removeprefix("---\n").partition("\n---\n")
if not separator or "name: workos-control" not in front.splitlines():
    raise ValueError("Missing workos-control skill metadata")
if len(body.encode()) > 2048 or any("workos_" + tool not in body for tool in profile["tools"]):
    raise ValueError("Check the v1 instruction size and tool coverage")
# Both App Server and Claude Code receive the same instructions, including
# sessions where the native harness cannot read a skills directory.
profile["instructions"] = body.strip()
payload = (json.dumps(profile, sort_keys=True, separators=(",", ":")) + "\n").encode()
target = root / "dist/WorkAgent-v1.zip"
target.parent.mkdir(exist_ok=True)
with zipfile.ZipFile(target, "w") as archive:
    for name, data in [("agent.json", payload), (skill.relative_to(root).as_posix(), source.encode())]:
        entry = zipfile.ZipInfo(name)
        entry.create_system = 3
        entry.external_attr = 0o100644 << 16
        archive.writestr(entry, data)
print(hashlib.sha256(target.read_bytes()).hexdigest(), target.name)
