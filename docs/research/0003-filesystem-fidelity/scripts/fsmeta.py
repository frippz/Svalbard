"""macOS metadata calls that Python's standard library lacks on Darwin.

os.listxattr and friends are documented as Linux-only
(https://docs.python.org/3/library/os.html#linux-extended-attributes), so
extended attributes and ACLs go through libc with ctypes. Every call works on the link itself, never
its target, so a symlink's own metadata is read and written.
"""

import ctypes
import ctypes.util
import errno
import os

_libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
_XATTR_NOFOLLOW = 0x0001
_ACL_TYPE_EXTENDED = 0x00000100

_libc.listxattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_int]
_libc.listxattr.restype = ctypes.c_ssize_t
_libc.getxattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p,
                           ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
_libc.getxattr.restype = ctypes.c_ssize_t
_libc.setxattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p,
                           ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
_libc.setxattr.restype = ctypes.c_int
_libc.acl_get_link_np.argtypes = [ctypes.c_char_p, ctypes.c_int]
_libc.acl_get_link_np.restype = ctypes.c_void_p
_libc.acl_to_text.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_ssize_t)]
_libc.acl_to_text.restype = ctypes.c_void_p
_libc.acl_free.argtypes = [ctypes.c_void_p]


def _fail(what, path):
    err = ctypes.get_errno()
    raise OSError(err, f"{what}: {os.strerror(err)}", path)


def listxattr(path):
    """Names of the extended attributes of path, sorted, as str."""
    p = os.fsencode(path)
    size = _libc.listxattr(p, None, 0, _XATTR_NOFOLLOW)
    if size < 0:
        _fail("listxattr", path)
    if size == 0:
        return []
    buf = ctypes.create_string_buffer(size)
    size = _libc.listxattr(p, buf, size, _XATTR_NOFOLLOW)
    if size < 0:
        _fail("listxattr", path)
    return sorted(n.decode() for n in buf.raw[:size].split(b"\0") if n)


def getxattr(path, name):
    """The value of one extended attribute as bytes, or None when absent."""
    p, n = os.fsencode(path), name.encode()
    size = _libc.getxattr(p, n, None, 0, 0, _XATTR_NOFOLLOW)
    if size < 0:
        if ctypes.get_errno() == errno.ENOATTR:
            return None
        _fail(f"getxattr {name}", path)
    buf = ctypes.create_string_buffer(size)
    size = _libc.getxattr(p, n, buf, size, 0, _XATTR_NOFOLLOW)
    if size < 0:
        _fail(f"getxattr {name}", path)
    return buf.raw[:size]


def setxattr(path, name, value):
    if _libc.setxattr(os.fsencode(path), name.encode(), value, len(value), 0, _XATTR_NOFOLLOW) != 0:
        _fail(f"setxattr {name}", path)


def acl_text(path):
    """The extended ACL of path as text, or None when it has none."""
    acl = _libc.acl_get_link_np(os.fsencode(path), _ACL_TYPE_EXTENDED)
    if not acl:
        if ctypes.get_errno() == errno.ENOENT:  # no ACL
            return None
        _fail("acl_get_link_np", path)
    try:
        length = ctypes.c_ssize_t()
        text = _libc.acl_to_text(acl, ctypes.byref(length))
        if not text:
            _fail("acl_to_text", path)
        try:
            return ctypes.string_at(text, length.value).decode()
        finally:
            _libc.acl_free(text)
    finally:
        _libc.acl_free(acl)
