"""Ethernet backend for VCU128. See ./board for the S4 target and model paths.
--reuse-replies preserves raw generated IDs and empty thinking blocks across
Qwen3.5 turns. This may change subsequent answers compared with stock chat.
"""
import sys

import opentpu.host.board as board
from opentpu.host import chat

from otpu_eth import BOARD_IP, EthTransport


def _transport(dev=None, *args, **kw):
    host = dev if dev and not str(dev).startswith("/dev/") else BOARD_IP
    return EthTransport(host)


board.XdmaTransport = _transport

if __name__ == "__main__":
    if "--reuse-replies" in sys.argv:
        from qwen_reuse import ReuseChat
        sys.argv.remove("--reuse-replies")
        chat.Chat = ReuseChat
    from chat_utf8 import utf8_erase
    with utf8_erase(sys.stdin):
        sys.exit(chat.main())
