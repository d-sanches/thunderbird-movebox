"""Build source distribution archives for GitHub Releases (no dependencies)."""
from pathlib import Path
from zipfile import ZipFile, ZIP_DEFLATED

repo = Path(__file__).resolve().parents[1]
out = repo / "dist"
out.mkdir(exist_ok=True)
version = "1.9.1"
packages = {
    f"Thunderbird-MBOX-Mover-v{version}-Windows.zip": [
        "windows/START_Windows.cmd", "windows/Thunderbird_MBOX_Mover_Windows.ps1",
        "docs/Thunderbird_MBOX_Mover_README_v1.9.1.html",
    ],
    f"Thunderbird-MBOX-Mover-v{version}-Linux.zip": [
        "linux/Thunderbird_MBOX_Mover_Linux_v1.9.1.sh",
        "docs/Thunderbird_MBOX_Mover_README_v1.9.1.html",
    ],
}
for archive, files in packages.items():
    with ZipFile(out / archive, "w", ZIP_DEFLATED) as z:
        for file in files:
            # Deliver files at archive root for easy double-click launch on Windows.
            z.write(repo / file, arcname=Path(file).name)
    print(out / archive)
