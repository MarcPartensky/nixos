"""Add a library folder to Steam's list, unless it is there or Steam runs."""
import os
import re
import secrets
import shutil
import sys

lib = os.path.realpath(sys.argv[1])
steam = os.path.expanduser("~/.local/share/Steam")


def steam_running():
    try:
        with open(os.path.expanduser("~/.steam/steam.pid")) as f:
            pid = int(f.read())
        with open(f"/proc/{pid}/comm") as f:
            return "steam" in f.read()
    except (OSError, ValueError):
        return False


def content_id():
    """Identity of the library, stored on the drive itself."""
    path = os.path.join(lib, "libraryfolder.vdf")
    if os.path.exists(path):
        with open(path) as f:
            found = re.search(r'"contentid"\s+"(\d+)"', f.read())
        return found.group(1) if found else "0"
    new = str(secrets.randbelow(2**31 - 1) + 1)
    with open(path, "w") as f:
        f.write(f'"libraryfolder"\n{{\n\t"contentid"\t\t"{new}"\n\t"label"\t\t""\n}}\n')
    return new


def add(path):
    with open(path) as f:
        text = f.read()
    known = re.findall(r'"path"\s+"([^"]*)"', text)
    if lib in known:
        return
    end = text.rstrip()
    if not end.startswith('"libraryfolders"') or not end.endswith("}"):
        sys.exit(f"unexpected format: {path}")
    index = max((int(n) for n in re.findall(r'(?m)^\t"(\d+)"\s*$', text)), default=-1) + 1
    entry = (
        f'\t"{index}"\n\t{{\n\t\t"path"\t\t"{lib}"\n\t\t"label"\t\t""\n'
        f'\t\t"contentid"\t\t"{content_id()}"\n\t\t"totalsize"\t\t"0"\n'
        '\t\t"apps"\n\t\t{\n\t\t}\n\t}\n'
    )
    shutil.copy2(path, path + ".before-external")
    with open(path, "w") as f:
        f.write(end[:-1] + entry + "}\n")


if '"' in lib or "\\" in lib:
    sys.exit("unsupported characters in the path")
if not steam_running():
    for name in ("config/libraryfolders.vdf", "steamapps/libraryfolders.vdf"):
        target = os.path.join(steam, name)
        if os.path.exists(target):
            add(target)
