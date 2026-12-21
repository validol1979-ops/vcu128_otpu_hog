"""Exercise the Linux line discipline without a board or model."""

import io
import os
import pty
import sys
import termios

import pytest

from chat_utf8 import utf8_erase


@pytest.mark.skipif(not sys.platform.startswith("linux"), reason="Linux IUTF8")
@pytest.mark.parametrize("enabled", [False, True])
def test_erase_cyrillic(enabled):
    master, slave = pty.openpty()
    with os.fdopen(master, "wb", buffering=0) as keyboard, os.fdopen(slave, "rb") as tty:
        attrs = termios.tcgetattr(slave)
        attrs[0] = (attrs[0] & ~0x4000) | (0x4000 if enabled else 0)
        attrs[3] |= termios.ICANON
        attrs[6][termios.VERASE] = b"\x7f"
        termios.tcsetattr(slave, termios.TCSANOW, attrs)
        with utf8_erase(tty):
            prefix = "0" * 47
            keyboard.write((prefix + "а\x7fб\n").encode())
            assert tty.readline().decode() == prefix + "б\n"
        assert termios.tcgetattr(slave) == attrs


def test_redirected_input():
    stream = io.StringIO("привет")
    with utf8_erase(stream):
        assert stream.read() == "привет"
