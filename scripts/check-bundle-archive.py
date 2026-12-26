"""Refuse a build archive that could write outside cal-gate.app. The build job ran third-party code; the signing
job, which holds the keys, unpacks its result.

    python3 scripts/check-bundle-archive.py ARCHIVE [FOLDER]

With FOLDER, where the archive was unpacked, also refuse anything there that the archive's index does not list:
unpackers can write entries that are missing from the index.
"""
import os
import stat
import struct
import sys
import unicodedata
import zipfile

ROOT = "cal-gate.app"


def local_name(archive, item):
    """The name in front of the file's data. Unpackers may use it instead of the one in the ZIP's index."""
    archive.fp.seek(item.header_offset)
    header = archive.fp.read(30)
    return archive.fp.read(struct.unpack("<H", header[26:28])[0]) if header[:4] == b"PK\3\4" else None


def same(name):
    """Equal for two spellings that a Mac's file system treats as one name."""
    return unicodedata.normalize("NFD", unicodedata.normalize("NFD", name).casefold())


def problem(archive):
    links = set()
    names = []
    for item in archive.infolist():
        encoding = "utf-8" if item.flag_bits & 0x800 else "cp437"
        if local_name(archive, item) != item.orig_filename.encode(encoding):
            return f"{item.filename!r} has two names"
        name = item.filename.rstrip("/")
        parts = name.split("/")
        if parts[0] != ROOT or any(part in ("", ".", "..") for part in parts):
            return f"unexpected path {item.filename!r}"
        kind = stat.S_IFMT(item.external_attr >> 16)
        if kind == stat.S_IFLNK:
            target = archive.read(item).decode("utf-8", "replace")
            # Sparkle.framework needs links; they may only point down inside that framework. ".." is refused, because
            # where it leads depends on the links before it.
            framework = f"{ROOT}/Contents/Frameworks/Sparkle.framework"
            if target.startswith("/") or ".." in target.split("/") or not name.startswith(framework + "/"):
                return f"link {name!r} points to {target!r}"
            links.add(same(name))
        elif kind not in (0, stat.S_IFREG, stat.S_IFDIR):
            return f"special file {name!r}"
        names.append(name)
    if len(names) != len(set(same(n) for n in names)):
        return "two entries with the same name"
    for name in names:
        if any(same(name).startswith(link + "/") for link in links):
            return f"{name!r} goes through a link"
    return None if names else "the archive is empty"


def unpacked_problem(archive, folder):
    """Compares files, folders and link targets with the index. None when they are the same."""
    expected = {}
    for item in archive.infolist():
        name = item.filename.rstrip("/")
        kind = stat.S_IFMT(item.external_attr >> 16)
        if kind == stat.S_IFLNK:
            expected[name] = archive.read(item).decode("utf-8", "replace")
        else:
            expected[name] = "folder" if item.is_dir() else "file"
        while "/" in name:
            name = name.rpartition("/")[0]
            expected.setdefault(name, "folder")
    seen = {}
    for root, folders, files in os.walk(folder):
        for name in folders + files:
            path = os.path.join(root, name)
            kind = os.lstat(path).st_mode
            seen[os.path.relpath(path, folder)] = (os.readlink(path) if stat.S_ISLNK(kind) else "folder" if stat.S_ISDIR(kind)
                                                   else "file" if stat.S_ISREG(kind) else "special file")
    different = sorted(name for name in expected.keys() | seen.keys() if expected.get(name) != seen.get(name))
    return f"{different[0]!r} was not unpacked as listed" if different else None


if __name__ == "__main__":
    with zipfile.ZipFile(sys.argv[1]) as opened:
        found = problem(opened) or (unpacked_problem(opened, sys.argv[2]) if len(sys.argv) > 2 else None)
    if found:
        sys.exit(f"Refusing the archive: {found}")
