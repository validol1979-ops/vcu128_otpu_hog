"""Token continuity tests using the real chat loop and a deterministic board stub."""
from types import SimpleNamespace
from unittest.mock import Mock

import pytest

from qwen_reuse import ReuseChat, Spec


class Tokenizer:
    chat_template = "test"

    def encode(self, text, **kwargs):
        assert text == "<|im_end|>\n"
        return [90, 91]

    def apply_chat_template(self, history, **kwargs):
        assert len(history) == 1
        return [1] + [2] * len(history[0]["content"]) + [3]

    def decode(self, ids, **kwargs):
        # Multiple token IDs can decode to the same string.
        return "x" * len(ids)


class Engine:
    can_generate = stateful = True
    cap = 64
    pos = 0

    def __init__(self):
        self.spec = Mock(spec=Spec, eos=(90,), softcap=None, mtp=False)
        self.stats = []
        self.inputs = []

    def prefill_chunks(self, ids, **kwargs):
        self.inputs.append(ids.copy())
        self.pos += len(ids)
        self.stats.append({})
        yield ids, [0.1, 0.9]

    def generate_card(self, token, n, on_token, **kwargs):
        generated = [12, 13, 90][:n]
        self.pos += len(generated)
        for t in generated:
            on_token(t)
        return generated

    def reset(self):
        self.pos = 0


def make(limit=5):
    pick = Mock(greedy=True, softcap=None, return_value=11)
    return ReuseChat(Engine(), Tokenizer(), False, pick, limit)


@pytest.mark.parametrize("limit,pending", [(5, []), (3, [13]), (1, [11])])
def test_next_question(limit, pending):
    c = make(limit)
    c.ask("a")
    before = list(c.fed)
    _, turn = c.ask("b")
    assert turn.reused == len(before)
    assert c.eng.inputs[-1] == pending + [90, 91, 1, 2, 3]
    assert c.fed[:len(before)] == before
    assert c.fed == c._prompt + c._reply[:len(c.fed)-len(c._prompt)]


def test_continue_and_reset():
    c = make(2)
    c.ask("a")
    c.resume()
    prior = list(c.fed)
    _, turn = c.ask("b")
    assert turn.reused == len(prior)
    assert c._prompt == prior + [13, 90, 91, 1, 2, 3]
    c.reset()
    _, turn = c.ask("c")
    assert turn.reused == 0 and c._prompt == [1, 2, 3]


def test_overflow_does_not_poison_history():
    c = make()
    c.ask("a")
    previous = list(c.fed)
    assert c.ask("a"*80)[1].end == "cap"
    assert c.ask("b")[1].reused == len(previous)


def test_mismatch():
    c = make()
    c.ask("a")
    c.fed[0] = 100
    with pytest.raises(RuntimeError, match="Cache position"):
        c.ask("b")


def test_thinking_rejected():
    with pytest.raises(ValueError, match="thinking"):
        ReuseChat(Engine(), Tokenizer(), True, SimpleNamespace(), 5)
