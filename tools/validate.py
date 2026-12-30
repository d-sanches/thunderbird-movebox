"""Static syntax verification only. Does not run the mailbox mover."""
from pathlib import Path
import subprocess
import sys

repo = Path(__file__).resolve().parents[1]
script = repo / "linux" / "Thunderbird_MBOX_Mover_Linux_v1.9.1.sh"
text = script.read_text(encoding="utf-8")
marker = "<<'TB_MBOX_MOVER_PY'"
if marker not in text or "\nTB_MBOX_MOVER_PY" not in text:
    raise SystemExit("Missing embedded Python script delimiters")
source = text.split(marker, 1)[1].rsplit("\nTB_MBOX_MOVER_PY", 1)[0]
compile(source, str(script) + ":embedded-python", "exec")
subprocess.run(["bash", "-n", str(script)], check=True)

readme = repo / "docs" / "Thunderbird_MBOX_Mover_README_v1.9.1.html"
assert readme.is_file(), "Missing multilingual documentation"
assert "Made by Douglas Sanches" in text, "Missing author attribution"
win = (repo / "windows" / "Thunderbird_MBOX_Mover_Windows.ps1").read_text(encoding="utf-8-sig")
assert "Made by Douglas Sanches" in win, "Missing Windows author attribution"
print("Linux Bash and embedded Python syntax OK; required source files present.")
