"""Embedding integration.

LexicalEmbedder hashes words, word pairs and character trigrams into 768
dimensions (the size fixed by question_embeddings.embedding). It is offline
and deterministic, and matches shared vocabulary, NOT meaning: "MI" and
"heart attack" are unrelated to it. A semantic model can replace it by
implementing Embedder under a new model_name; vectors are stored per model.
"""

import hashlib
import math
import re
from typing import Protocol

DIMENSIONS = 768

_STOPWORDS = frozenset(
    "a an and are as at be by for from in is it of on or that the to was were which "
    "with following all except not true false about most".split()
)


class Embedder(Protocol):
    model_name: str

    def embed(self, text: str) -> list[float]: ...


class LexicalEmbedder:
    model_name = "lexical-hash-768-v1"

    def embed(self, text: str) -> list[float]:
        words = [w for w in re.findall(r"[a-z0-9]+", text.lower()) if w not in _STOPWORDS]
        vector = [0.0] * DIMENSIONS
        for word in words:
            self._add(vector, "w:" + word, 1.0)
            padded = f"^{word}$"
            trigrams = [padded[i:i + 3] for i in range(len(padded) - 2)]
            for trigram in trigrams:
                self._add(vector, "t:" + trigram, 0.5 / len(trigrams) ** 0.5)
        for first, second in zip(words, words[1:]):
            self._add(vector, f"b:{first} {second}", 0.5)

        norm = math.sqrt(sum(v * v for v in vector))
        if norm == 0:
            raise ValueError("text has no content to embed")
        return [v / norm for v in vector]

    @staticmethod
    def _add(vector: list[float], feature: str, weight: float) -> None:
        digest = int.from_bytes(hashlib.blake2b(feature.encode(), digest_size=8).digest())
        vector[(digest >> 1) % DIMENSIONS] += weight if digest & 1 else -weight


_embedder = LexicalEmbedder()


def get_embedder() -> Embedder:
    return _embedder
