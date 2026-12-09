#!/usr/bin/env python3
"""Builds the fidelity fixture: one small tree that holds each macOS file
characteristic the fidelity spike (#3) measures. Every byte, name, mode and
timestamp is fixed, so two runs on one machine produce the same fixture;
the folder icon comes from a system app and birth times are local time, so
another macOS version or time zone may differ.

    make-fixture.py DEST

DEST must not exist. For the case-sensitivity entries its parent must be on
a case-sensitive volume; run-experiment.sh creates one on a disk image. The
script writes nothing outside DEST.

A dataless file, such as an evicted iCloud Drive placeholder, is not
created: only a File Provider extension can produce one, and the one at
hand is the developer's real iCloud account, which the Safety rules keep
out of experiments. The findings document records this.
"""

import os
import plistlib
import stat
import subprocess
import sys
import unicodedata

sys.dont_write_bytecode = True  # keep __pycache__ out of the checkout
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fsmeta  # noqa: E402

# Birth times are set well before modification times: on APFS an mtime
# earlier than the birth time drags the birth time back with it, which
# would hide an engine that never restores birth time.
BIRTH_BASE = "01/01/2001 00:00:00"  # SetFile's format, local time
MTIME_BASE_NS = 1262347200_000000000  # 2010-01-01T12:00:00Z
ATIME_BASE_NS = 1577880000_000000000  # 2020-01-01T12:00:00Z
EVERYONE_GID = 12  # a group every user belongs to, other than the default staff


def run(*cmd):
    subprocess.run(cmd, check=True)


def write(path, data, mode=0o644):
    with open(path, "wb") as f:
        f.write(data)
    os.chmod(path, mode)


def main(dest):
    if os.path.lexists(dest):
        sys.exit(f"refusing: {dest} exists")
    os.mkdir(dest)
    os.chdir(dest)

    # Extended attributes: text, binary with NUL bytes, a 16 KiB value, and
    # the quarantine attribute that Gatekeeper reads.
    os.mkdir("xattr")
    write("xattr/plain.txt", b"file with extended attributes\n")
    fsmeta.setxattr("xattr/plain.txt", "org.svalbard.text", b"text value")
    fsmeta.setxattr("xattr/plain.txt", "org.svalbard.binary", bytes(range(256)))
    fsmeta.setxattr("xattr/plain.txt", "org.svalbard.large", bytes(i % 251 for i in range(16384)))
    fsmeta.setxattr("xattr/plain.txt", "com.apple.quarantine",
                    b"0081;5f5e1000;Svalbard fixture;")
    os.mkdir("xattr/dir-with-xattr")
    fsmeta.setxattr("xattr/dir-with-xattr", "org.svalbard.dir", b"on a directory")

    # A resource fork larger than 64 KiB, so a reader that takes it in
    # fixed-size pieces shows, written through the named-fork path. Finder
    # info carries a type and creator code.
    os.mkdir("rsrc")
    write("rsrc/forked.txt", b"data fork\n")
    with open("rsrc/forked.txt/..namedfork/rsrc", "wb") as f:
        f.write(bytes((i * 7) % 256 for i in range(200 * 1024)))
    run("/usr/bin/SetFile", "-t", "TEXT", "-c", "SVLB", "rsrc/forked.txt")
    # A custom folder icon, the common way a modern Mac still gets a large
    # resource fork: Finder stores the icon in the fork of "Icon\r" inside
    # the folder and flags the folder in its Finder info.
    os.mkdir("rsrc/custom-icon-folder")
    run("/usr/bin/osascript", "-l", "JavaScript", "-e",
        'ObjC.import("AppKit"); const ws = $.NSWorkspace.sharedWorkspace;'
        ' ws.setIconForFileOptions(ws.iconForFile("/System/Applications/Calculator.app"),'
        f' "{os.path.abspath("rsrc/custom-icon-folder")}", 0)')

    # Finder tags, stored as a binary plist in an extended attribute the way
    # Finder writes them: "name\ncolour-number".
    os.mkdir("tags")
    write("tags/tagged.txt", b"file with Finder tags\n")
    fsmeta.setxattr("tags/tagged.txt", "com.apple.metadata:_kMDItemUserTags",
                    plistlib.dumps(["Red\n6", "Svalbard\n0"], fmt=plistlib.FMT_BINARY))

    # POSIX permissions, including setuid, setgid and the sticky bit, which a
    # user may set on their own files.
    os.mkdir("perms")
    for name, mode in [("0600", 0o600), ("0644", 0o644), ("0755", 0o755),
                       ("0444", 0o444), ("4755-setuid", 0o4755), ("2755-setgid", 0o2755)]:
        write(f"perms/{name}", f"mode {name}\n".encode(), mode)
    os.mkdir("perms/dir-0700")
    os.chmod("perms/dir-0700", 0o700)
    os.mkdir("perms/dir-1777-sticky")
    os.chmod("perms/dir-1777-sticky", 0o1777)

    # ACLs with well-known groups only, so no user's GUID reaches the
    # results; the directory entry is inherited by the file created in it.
    os.mkdir("acl")
    write("acl/file.txt", b"file with an ACL\n")
    run("/bin/chmod", "+a", "everyone deny delete", "acl/file.txt")
    run("/bin/chmod", "+a", "staff allow read,write,append", "acl/file.txt")
    os.mkdir("acl/inheriting-dir")
    run("/bin/chmod", "+a", "staff allow list,add_file,search,file_inherit,directory_inherit",
        "acl/inheriting-dir")
    write("acl/inheriting-dir/child.txt", b"inherits its ACL\n")

    # Symbolic links: relative, to a directory, dangling and absolute.
    os.mkdir("links")
    write("links/target.txt", b"symlink target\n")
    os.symlink("target.txt", "links/relative")
    os.symlink("../xattr", "links/to-dir")
    os.symlink("does-not-exist", "links/dangling")
    os.symlink("/usr/bin/true", "links/absolute")

    # Hard links: three names, two directories, one inode.
    os.makedirs("hardlinks/sub")
    write("hardlinks/a.txt", b"hard-linked content\n")
    os.link("hardlinks/a.txt", "hardlinks/b.txt")
    os.link("hardlinks/a.txt", "hardlinks/sub/c.txt")

    # Ownership the user can set: a group other than the default.
    os.mkdir("owner")
    write("owner/group-everyone.txt", b"group everyone\n")
    os.chown("owner/group-everyone.txt", -1, EVERYONE_GID)

    # BSD file flags: Finder's "hidden" flag. Immutable flags are left out
    # so the disposable tree can always be deleted.
    os.mkdir("flags")
    write("flags/hidden.txt", b"hidden from Finder\n")

    # A sparse file: 64 MiB with data only at both ends.
    os.mkdir("sparse")
    with open("sparse/sparse.bin", "wb") as f:
        f.write(b"start of sparse file\n")
        f.seek(64 * 1024 * 1024 - 19)
        f.write(b"end of sparse file\n")

    # Unicode names in NFC and NFD in separate directories, because APFS
    # treats the two forms of a name as the same name in one directory, as
    # the findings document records.
    for form in ("NFC", "NFD"):
        os.makedirs(f"unicode/{form}")
        for name in ("café.txt", "Ångström.txt", "日本語のファイル.txt", "🧊 ice.txt"):
            n = unicodedata.normalize(form, name)
            write(os.path.join(f"unicode/{form}", n), f"{form} {name}\n".encode())

    # Names that differ only in case, with different contents.
    os.mkdir("case")
    write("case/readme.txt", b"lower case\n")
    write("case/README.txt", b"upper case\n")
    if len(os.listdir("case")) != 2:
        sys.exit("refusing: the destination is not on a case-sensitive volume")

    os.mkdir("empty-dir")

    # An application bundle, ad-hoc signed (no identity): codesign --verify
    # after restore checks its contents, modes and symlinks against the
    # signature in _CodeSignature. A signed script outside a bundle keeps its
    # signature in com.apple.cs.* extended attributes instead.
    app = "Fixture.app/Contents"
    os.makedirs(f"{app}/MacOS")
    os.makedirs(f"{app}/Resources")
    write(f"{app}/Info.plist", plistlib.dumps({
        "CFBundleExecutable": "Fixture",
        "CFBundleIdentifier": "org.svalbard.fixture",
        "CFBundleName": "Fixture",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "1",
    }))
    write(f"{app}/PkgInfo", b"APPL????")
    write(f"{app}/MacOS/Fixture", b"#!/bin/sh\necho fixture\n", 0o755)
    write(f"{app}/Resources/resource.txt", b"bundle resource\n")
    os.symlink("resource.txt", f"{app}/Resources/alias.txt")
    run("/usr/bin/codesign", "--sign", "-", "--force", "--deep", "Fixture.app")
    os.mkdir("signed-script")
    write("signed-script/tool.sh", b"#!/bin/sh\necho tool\n", 0o755)
    run("/usr/bin/codesign", "--sign", "-", "--force", "signed-script/tool.sh")

    # Flags and times last: creating entries changes directory mtimes.
    os.chflags("flags/hidden.txt", os.lstat("flags/hidden.txt").st_flags | stat.UF_HIDDEN)
    entries = sorted(set(walk(".")) - {"."}) + ["."]
    # Deepest first, so setting a child's times never touches a parent's after.
    entries.sort(key=lambda p: -p.count("/"))
    for i, rel in enumerate(entries):
        st = os.lstat(rel)
        if st.st_nlink > 1 and not os.path.isdir(rel) and rel != min(
                p for p in entries if os.lstat(p).st_ino == st.st_ino):
            continue  # hard link: times belong to the inode, set once
        flags = ["-P"] if os.path.islink(rel) else []
        run("/usr/bin/SetFile", *flags, "-d", BIRTH_BASE, rel)
        # Sub-second, distinct mtimes expose truncation and mix-ups.
        os.utime(rel, ns=(ATIME_BASE_NS + i, MTIME_BASE_NS + i * 1_000_123_457),
                 follow_symlinks=False)


def walk(top):
    yield top
    for root, dirs, files in os.walk(top):
        for name in dirs + files:
            yield os.path.join(root, name)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
