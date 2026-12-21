"""UTF-8 character erase for Linux terminals created without IUTF8."""

import sys
from contextlib import contextmanager


@contextmanager
def utf8_erase(stream):
    if not sys.platform.startswith("linux") or not stream.isatty():
        yield
        return

    import termios

    # Linux exposes IUTF8 in its tty ABI, but not all Python builds export it.
    flag = getattr(termios, "IUTF8", 0x4000)
    fd = stream.fileno()
    attrs = termios.tcgetattr(fd)
    if attrs[0] & flag:
        yield
        return

    attrs[0] |= flag
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    try:
        yield
    finally:
        # Preserve unrelated changes made by the terminal or the chat UI.
        try:
            attrs = termios.tcgetattr(fd)
            attrs[0] &= ~flag
            termios.tcsetattr(fd, termios.TCSANOW, attrs)
        except termios.error:
            pass  # The terminal may already have disconnected.
