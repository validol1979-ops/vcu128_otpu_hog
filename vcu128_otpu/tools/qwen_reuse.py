"""Append-only text chat for Qwen3.5. The previous generation prompt, including
its empty think block, remains in the model context. This can change replies
compared with re-rendering history using the stock chat template.
"""
from opentpu.host.chat import Chat
from opentpu.llm.qwen35 import Spec


class ReuseChat(Chat):
    """Keep the exact input IDs of the last accepted prompt and raw reply IDs."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        if (not isinstance(self.eng.spec, Spec) or self.think or self.use_mtp
                or not self.tok.chat_template):
            raise ValueError("Reply reuse requires Qwen3.5 text chat without thinking or MTP")
        self._close = self.tok.encode("<|im_end|>\n", add_special_tokens=False)
        if not self._close or self._close[0] not in self.eng.spec.eos:
            raise ValueError("Unexpected Qwen end-of-message token")
        self._prompt = []

    def reset(self):
        super().reset()
        self._prompt = []

    def reply_start(self, ids):
        # No rollback at the next question, so no DeltaNet snapshot is needed.
        return None

    def _template(self, add_prompt=True, history=None):
        if history is not None or not add_prompt:
            return super()._template(add_prompt, history)
        if self.images:
            raise ValueError("Reply reuse supports text only")
        # Tokenize only the new user message, with its generation prompt.
        ids = super()._template(history=self.history[-1:])
        if len(self.history) > 1:
            # EOS isn't in _reply. At max_new the last generated token may
            # still be pending on the board. Chat.ask feeds ids[len(fed):].
            ids = self._prompt + self._reply + self._close + ids
        if len(ids) < self.eng.cap:
            if self.eng.pos != len(self.fed) or ids[:len(self.fed)] != self.fed:
                raise RuntimeError("Cache position mismatch. Use /reset before continuing.")
            # Chat.ask rejects oversized prompts without changing the history.
            self._prompt = ids
        return ids
