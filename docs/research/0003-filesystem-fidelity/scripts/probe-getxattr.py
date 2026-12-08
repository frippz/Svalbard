#!/usr/bin/env python3
"""Calls getxattr with a 4 KiB buffer, as the Rust xattr crate's first try
does, on a resource fork and on an ordinary 16 KiB attribute, and prints
what macOS returns: a byte count, or the error.

    probe-getxattr.py FORKED-FILE FILE-WITH-org.svalbard.large
"""

import ctypes
import os
import sys

sys.dont_write_bytecode = True  # keep __pycache__ out of the checkout
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fsmeta  # noqa: E402

for path, name in [(sys.argv[1], "com.apple.ResourceFork"), (sys.argv[2], "org.svalbard.large")]:
    full = len(fsmeta.getxattr(path, name))
    buf = ctypes.create_string_buffer(4096)
    n = fsmeta._libc.getxattr(os.fsencode(path), name.encode(), buf, 4096, 0, 0x0001)
    got = f"returned {n} bytes" if n >= 0 else f"failed: {os.strerror(ctypes.get_errno())}"
    print(f"{name}: {full} bytes; getxattr with a 4096-byte buffer {got}")
