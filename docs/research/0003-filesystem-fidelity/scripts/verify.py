#!/usr/bin/env python3
"""Compares a restored tree with its source, one macOS file characteristic
at a time, and prints a Markdown table of preserved, altered and lost.

    verify.py SOURCE RESTORED

Each row checks the source entries that carry the characteristic:
preserved when every restored entry matches, lost when an entry or the
characteristic is missing, altered when it is present but different. Names
are compared as raw bytes, so a restore that normalizes Unicode shows up.
The script only reads both trees.
"""

import hashlib
import os
import stat
import subprocess
import sys
import unicodedata

sys.dont_write_bytecode = True  # keep __pycache__ out of the checkout
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fsmeta  # noqa: E402

# Set by macOS itself on files a process creates, so it differs between any
# source and restore; reported in its own row, left out of the others.
SYSTEM_XATTRS = {"com.apple.provenance"}
RSRC, FINFO = "com.apple.ResourceFork", "com.apple.FinderInfo"
TAGS, QUARANTINE = "com.apple.metadata:_kMDItemUserTags", "com.apple.quarantine"


def entries(top):
    """Every entry below top as a relative bytes path, without following links."""
    out = []
    for root, dirs, files in os.walk(os.fsencode(top)):
        for name in dirs + files:
            out.append(os.path.relpath(os.path.join(root, name), os.fsencode(top)))
    return sorted(out)


class Tree:
    def __init__(self, top):
        self.top = os.fsencode(top)
        self.cache = {}
        self.names = {}

    def path(self, rel):
        return os.path.join(self.top, rel)

    def present(self, rel):
        """Whether rel exists with exactly these name bytes. APFS looks
        names up regardless of Unicode normalization, and a default volume
        regardless of case, so lstat alone would find a renamed entry."""
        if rel == b"":
            return True
        parent, name = os.path.split(rel)
        if not self.present(parent):
            return False
        if parent not in self.names:
            try:
                self.names[parent] = set(os.listdir(self.path(parent) if parent else self.top))
            except (FileNotFoundError, NotADirectoryError):
                self.names[parent] = set()
        return name in self.names[parent]

    def lstat(self, rel):
        if rel not in self.cache:
            self.cache[rel] = os.lstat(self.path(rel)) if self.present(rel) else None
        return self.cache[rel]

    def xattr(self, rel, name):
        return fsmeta.getxattr(self.path(rel), name)

    def xattrs(self, rel):
        p = self.path(rel)
        return {n: fsmeta.getxattr(p, n) for n in fsmeta.listxattr(p) if n not in SYSTEM_XATTRS}

    def sha(self, rel):
        """Contents of a regular file; anything else, such as a symlink
        restored in its place, yields its type instead of its target's."""
        if not stat.S_ISREG(self.lstat(rel).st_mode):
            return f"type {stat.S_IFMT(self.lstat(rel).st_mode):o}"
        with open(self.path(rel), "rb") as f:
            return hashlib.file_digest(f, "sha256").hexdigest()


def compare(src, dst, items, value, fmt=repr):
    """Row status from value(tree, rel) on each item: None means absent."""
    lost, altered = [], []
    for rel in items:
        if dst.lstat(rel) is None:
            lost.append(f"{os.fsdecode(rel)}: missing")
            continue
        a, b = value(src, rel), value(dst, rel)
        if a == b:
            continue
        if b is None:
            lost.append(f"{os.fsdecode(rel)}: absent")
        else:
            altered.append(f"{os.fsdecode(rel)}: {fmt(a)} -> {fmt(b)}")
    return status(len(items), lost, altered)


def status(n, lost, altered):
    if n == 0:
        return ("n/a", 0, "nothing in the source to check")
    if lost:
        return (f"lost ({len(lost)}/{n})", n, "; ".join((lost + altered)[:3]))
    if altered:
        return (f"altered ({len(altered)}/{n})", n, "; ".join(altered[:3]))
    return ("preserved", n, "")


def codesign_ok(tree, rel):
    r = subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict",
                        tree.path(rel)], capture_output=True, text=True)
    return r.returncode == 0, r.stderr.strip().splitlines()[-1:] or [""]


def rows(src, dst):
    every = entries(src.top)
    files = [r for r in every if stat.S_ISREG(src.lstat(r).st_mode)]
    dirs = [r for r in every if stat.S_ISDIR(src.lstat(r).st_mode)]
    links = [r for r in every if stat.S_ISLNK(src.lstat(r).st_mode)]
    not_links = files + dirs

    def kind(t, r):
        st = t.lstat(r)
        return stat.S_IFMT(st.st_mode) if st else None

    yield "Entries present, by type", compare(src, dst, every, kind)

    # Unicode: a restored name that exists only in another normalization
    # form is altered, not lost.
    uni = [r for r in files if r.startswith(b"unicode/")]
    lost, altered = [], []
    for rel in uni:
        if dst.lstat(rel) is not None:
            continue
        name = os.fsdecode(os.path.basename(rel))
        parent = dst.path(os.path.dirname(rel))
        names = os.listdir(parent) if os.path.isdir(parent) else []
        other = [n for n in names if unicodedata.normalize("NFC", os.fsdecode(n))
                 == unicodedata.normalize("NFC", name)]
        (altered if other else lost).append(
            f"{os.fsdecode(rel)} ({ascii(name)}) -> {ascii(os.fsdecode(other[0])) if other else 'missing'}")
    yield "Unicode names, NFC and NFD (bytes)", status(len(uni), lost, altered)

    case = [r for r in files if r.startswith(b"case/")]
    yield "Names differing only in case", compare(
        src, dst, case, lambda t, r: t.sha(r) if t.lstat(r) else None, lambda v: v and v[:12])

    yield "File contents", compare(src, dst, files, lambda t, r: t.sha(r), lambda v: v[:12])

    with_xattrs = [r for r in every if src.xattrs(r)]
    yield "Extended attributes (all but system-set)", compare(
        src, dst, with_xattrs, lambda t, r: t.xattrs(r) or None,
        lambda v: {k: len(x) for k, x in v.items()} if v else v)

    def one_xattr(name):
        items = [r for r in every if src.xattr(r, name) is not None]
        return compare(src, dst, items, lambda t, r: t.xattr(r, name),
                       lambda v: f"{len(v)} bytes" if v is not None else v)

    def fork(t, r):
        try:
            with open(t.path(r) + b"/..namedfork/rsrc", "rb") as f:
                return hashlib.sha256(f.read()).hexdigest()
        except OSError:
            return None

    forked = [r for r in files if src.xattr(r, RSRC) is not None]
    yield "Resource fork (..namedfork/rsrc)", compare(src, dst, forked, fork, lambda v: v and v[:12])
    yield "Finder info (type and creator)", one_xattr(FINFO)
    yield "Finder tags", one_xattr(TAGS)
    yield "Quarantine attribute", one_xattr(QUARANTINE)

    for label, rel in [("Signed script, signature in xattrs", b"signed-script/tool.sh"),
                       ("App bundle, codesign --verify --deep --strict", b"Fixture.app")]:
        if src.lstat(rel) is None:
            yield label, ("n/a", 0, "not in the source")
            continue
        src_ok, _ = codesign_ok(src, rel)
        if dst.lstat(rel) is None:
            yield label, ("lost (1/1)", 1, "missing")
        elif not src_ok:
            yield label, ("n/a", 0, "source signature does not verify")
        else:
            ok, err = codesign_ok(dst, rel)
            yield label, ("preserved", 1, "") if ok else ("altered (1/1)", 1, err[0].split(": ")[-1])

    yield "Permission bits (rwx)", compare(
        src, dst, not_links, lambda t, r: stat.S_IMODE(t.lstat(r).st_mode) & 0o777, oct)
    special = [r for r in not_links if src.lstat(r).st_mode & 0o7000]
    yield "setuid, setgid, sticky", compare(
        src, dst, special, lambda t, r: (stat.S_IMODE(t.lstat(r).st_mode) & 0o7000) or None, oct)

    with_acl = [r for r in not_links if fsmeta.acl_text(src.path(r))]
    yield "ACLs", compare(src, dst, with_acl, lambda t, r: fsmeta.acl_text(t.path(r)),
                          lambda v: v and " | ".join(v.strip().splitlines()[1:]))

    def target(t, r):
        return os.readlink(t.path(r)) if stat.S_ISLNK(t.lstat(r).st_mode) else None
    yield "Symbolic links (target)", compare(src, dst, links, target)

    groups = {}
    for r in files:
        st = src.lstat(r)
        if st.st_nlink > 1:
            groups.setdefault(st.st_ino, []).append(r)
    linked = [g for g in groups.values() if len(g) > 1]
    broken, missing = [], []
    for g in linked:
        inodes = {dst.lstat(r).st_ino if dst.lstat(r) else None for r in g}
        if None in inodes:
            missing.append(f"{', '.join(map(os.fsdecode, g))}: a name is missing")
        elif len(inodes) != 1:
            broken.append(f"{', '.join(map(os.fsdecode, g))}: {len(inodes - {None})} inodes")
    yield "Hard links (one inode)", status(len(linked), missing, broken)

    yield "Ownership (uid:gid)", compare(
        src, dst, every, lambda t, r: f"{t.lstat(r).st_uid}:{t.lstat(r).st_gid}", str)

    def mtime(t, r):
        return t.lstat(r).st_mtime_ns

    def ns(v):
        return f"{v // 10**9}.{v % 10**9:09d}"
    yield "Modification time, files (ns)", compare(src, dst, files, mtime, ns)
    yield "Modification time, directories (ns)", compare(src, dst, dirs, mtime, ns)
    yield "Modification time, symlinks (ns)", compare(src, dst, links, mtime, ns)

    # os.stat has no st_birthtime_ns on macOS; the float keeps microseconds.
    def birth(t, r):
        return round(t.lstat(r).st_birthtime * 10**6)

    def us(v):
        return f"{v // 10**6}.{v % 10**6:06d}"
    yield "Creation (birth) time, files and dirs (µs)", compare(src, dst, not_links, birth, us)
    yield "Creation (birth) time, symlinks (µs)", compare(src, dst, links, birth, us)

    flagged = [r for r in every if src.lstat(r).st_flags]
    yield "BSD flags (hidden)", compare(src, dst, flagged, lambda t, r: t.lstat(r).st_flags or None, hex)

    sparse = [r for r in files if r.startswith(b"sparse/")]

    def alloc(t, r):
        st = t.lstat(r)
        # Sparse while under half of its size is allocated.
        return "sparse" if st.st_blocks * 512 < st.st_size // 2 else f"{st.st_blocks * 512} bytes allocated"
    yield "Sparse file stays sparse", compare(src, dst, sparse, alloc, str)

    with_prov = [r for r in every if dst.lstat(r) and dst.xattr(r, "com.apple.provenance") is not None]
    yield "com.apple.provenance (set by macOS)", (
        "info", len(every), f"present on {len(with_prov)} of {len(every)} restored entries")

    yield "Dataless file (iCloud placeholder)", ("not tested", 0, "see the findings document")


def main(src, dst):
    s, d = Tree(src), Tree(dst)
    print("| Characteristic | Result | Checked | Detail |")
    print("| --- | --- | --- | --- |")
    for label, (result, n, detail) in rows(s, d):
        detail = detail.replace("|", "\\|").replace("\n", " ")
        print(f"| {label} | {result} | {n} | {detail} |")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2])
