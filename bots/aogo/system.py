"""What the bots ask of the system that Windows answers in its own way: a lock on a file, whether others can read one,
a file moved over another, and where the program `codex` is. Everywhere else it is POSIX's, as it was."""

import contextlib
import errno
import os
import re
import shlex
import shutil
import stat
import time
from pathlib import Path

WINDOWS = os.name == 'nt'
BINARY = getattr(os, 'O_BINARY', 0)  # os.open's flag for a file whose newlines stay as they are
PYTHON = 'python' if WINDOWS else 'python3'  # its name on the PATH
NO_WINDOW = 0x08000000 if WINDOWS else 0  # CREATE_NO_WINDOW: a console program run from here opens none
TRIES, WAIT = 50, 0.02  # replace's, and the seconds between them (lock's too)
# the groups that are more than the user, the system and its administrators, as Windows' SDDL text names them
GROUPS = {
    'WD': 'Everyone',
    'AN': 'Anonymous',
    'AU': 'Authenticated Users',
    'BU': 'Users',
    'BG': 'Guests',
    'IU': 'Interactive',
    'NU': 'Network',
}
READS = {'FA', 'FR', 'GA', 'GR', 'CC'}  # the rights, by their letters, that let one read a file
READ_BITS = 0x1 | 0x10000000 | 0x80000000  # the same as a number: FILE_READ_DATA, GENERIC_ALL, GENERIC_READ

if WINDOWS:
    import ctypes
    import msvcrt
    from ctypes import wintypes
else:
    import fcntl


def quoted(text):
    """a path as a word of a command line that a session gives its shell"""
    return f'"{text}"' if WINDOWS else shlex.quote(text)


def lock(file, wait=True):
    """the lock of an open descriptor, held until unlock: True; False when another has it and wait is false"""
    if not WINDOWS:
        try:
            fcntl.flock(file, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
        except BlockingIOError:
            return False
        return True
    while True:
        os.lseek(file, 0, os.SEEK_SET)
        try:
            msvcrt.locking(file, msvcrt.LK_NBLCK, 1)  # its own wait, LK_LOCK, gives up after ten seconds
            return True
        except OSError as error:  # another's: EACCES, or no number from Wine
            if error.errno in (errno.EBADF, errno.EINVAL):
                raise
            if not wait:
                return False
        time.sleep(WAIT)


def unlock(file):
    """the descriptor closed, and its lock let go"""
    try:
        if WINDOWS:  # a close alone lets go at a time of the system's choice
            os.lseek(file, 0, os.SEEK_SET)
            with contextlib.suppress(OSError):  # it held none
                msvcrt.locking(file, msvcrt.LK_UNLCK, 1)
    finally:
        os.close(file)


def replace(part, path):
    """part moved over path. Windows refuses it while somebody reads path: it is tried for a second"""
    for left in reversed(range(TRIES)):
        try:
            return os.replace(part, path)
        except PermissionError:
            if not WINDOWS or not left:
                raise
        time.sleep(WAIT)


def open_to(path, mask):
    """who else can read path and the command that ends it, (words, command), or None. mask: the bits its mode may not
    have; Windows has no modes, and its access list is asked instead, for the GROUPS alone: another account let in by
    its own name is not told. OSError when that cannot be told"""
    folder = os.path.isdir(path)
    if not WINDOWS:
        mode = stat.S_IMODE(os.stat(path).st_mode)
        return (f'mode {mode:03o}', f'chmod {"700" if folder else "600"} {path}') if mode & mask else None
    groups = groups_in(access_list(path))
    if not groups:
        return None
    user = f'{os.environ.get("USERNAME", "YOU")}:{"(OI)(CI)" if folder else ""}F'
    return (
        f'an access list that lets in {", ".join(groups)}',
        f'icacls "{path}" /inheritance:r /grant:r "{user}"',
    )


def groups_in(sddl):
    """the GROUPS that an access list, as SDDL text, lets read"""
    if 'D:' not in sddl or 'NO_ACCESS_CONTROL' in sddl:
        return ['Everyone']  # without a list everyone may do everything
    found = []
    for entry in re.findall(r'\(([^()]*)\)', sddl[sddl.index('D:') :]):
        kind, flags, rights, _, _, who = (entry.split(';') + [''] * 6)[:6]
        if kind != 'A' or who not in GROUPS or 'IO' in re.findall('..', flags):  # IO: only for what is made inside
            continue
        reads = int(rights, 16) & READ_BITS if rights.startswith('0x') else READS & set(re.findall('..', rights))
        if reads and GROUPS[who] not in found:
            found.append(GROUPS[who])
    return found


def access_list(path):
    """Windows: a file's access list as SDDL text"""
    advapi, kernel = ctypes.WinDLL('advapi32', use_last_error=True), ctypes.WinDLL('kernel32', use_last_error=True)
    free, get = kernel.LocalFree, advapi.GetNamedSecurityInfoW
    write = advapi.ConvertSecurityDescriptorToStringSecurityDescriptorW
    free.argtypes, free.restype = [ctypes.c_void_p], ctypes.c_void_p
    get.argtypes = [wintypes.LPCWSTR, ctypes.c_int, wintypes.DWORD] + [ctypes.c_void_p] * 5
    get.restype = wintypes.DWORD
    write.argtypes = [ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p, ctypes.c_void_p]
    described, text = ctypes.c_void_p(), ctypes.c_void_p()
    wrong = get(str(path), 1, 4, None, None, None, None, ctypes.byref(described))  # of a file, its access list
    if wrong:
        raise ctypes.WinError(wrong)
    try:
        if not write(described, 1, 4, ctypes.byref(text), None):
            raise ctypes.WinError(ctypes.get_last_error())
        try:
            return ctypes.wstring_at(text.value)
        finally:
            free(text)
    finally:
        free(described)


def written_elsewhere(path):
    """Windows: whether another process has path open to write: an open that lets nobody write is refused then"""
    kernel = ctypes.WinDLL('kernel32', use_last_error=True)
    create, close = kernel.CreateFileW, kernel.CloseHandle
    create.argtypes = [wintypes.LPCWSTR, *[wintypes.DWORD] * 2, ctypes.c_void_p, *[wintypes.DWORD] * 2, wintypes.HANDLE]
    create.restype, close.argtypes = wintypes.HANDLE, [wintypes.HANDLE]
    # to read, sharing reads and deletes alone; a file that is there
    handle = create(str(path), 0x80000000, 0x1 | 0x4, None, 3, 0, None)
    if handle == wintypes.HANDLE(-1).value:
        return ctypes.get_last_error() == 32  # ERROR_SHARING_VIOLATION
    close(handle)
    return False


def program(name, environ=None):
    """a program of the PATH as subprocess takes it, or None. Windows: name.exe or npm's name.cmd, looked for in the
    PATH's folders alone: its own search begins in the current one, a project's, where anybody may have put a file"""
    if not WINDOWS:
        return shutil.which(name)
    for folder in (os.environ if environ is None else environ).get('PATH', '').split(os.pathsep):
        for file in (Path(folder) / f'{name}.exe', Path(folder) / f'{name}.cmd'):
            if os.path.isabs(folder) and file.is_file():
                return str(file)
    return None
