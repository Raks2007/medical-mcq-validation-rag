"""Embedding integration. EMBEDDING_PROVIDER selects one:

ollama: OllamaEmbedder runs nomic-embed-text locally and matches meaning.

lexical (default): LexicalEmbedder hashes words, word pairs and character trigrams into 768
dimensions (the size fixed by question_embeddings.embedding). It is offline
and deterministic, and matches shared vocabulary, NOT meaning: "MI" and
"heart attack" are unrelated to it.

Vectors are stored per model_name. After switching, run scripts/reindex.py.
"""

import hashlib
import math
import re
from functools import lru_cache
from typing import Protocol

from app.core import config
from app.core.errors import DependencyUnavailableError, UpstreamResponseError
from app.integrations.ollama import OllamaClient

DIMENSIONS = 768

_STOPWORDS = frozenset(
    "a an and are as at be by for from in is it of on or that the to was were which "
    "with following all except not true false about most".split()
)


class Embedder(Protocol):
    model_name: str
    # Below this similarity a text is probably not about the keyword. None = unknown.
    min_related: float | None

    def embed(self, text: str, *, query: bool = False) -> list[float]:
        """`query` is True for a search text and False for a stored one."""
        ...


class LexicalEmbedder:
    model_name = "lexical-hash-768-v1"
    min_related = None

    def embed(self, text: str, *, query: bool = False) -> list[float]:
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


class OllamaEmbedder:
    model_name = "nomic-embed-text"
    # Measured on stored questions: related 0.57-0.78, unrelated up to 0.55.
    min_related = 0.6

    def __init__(self, client: OllamaClient):
        self._client = client

    def embed(self, text: str, *, query: bool = False) -> list[float]:
        # The model was trained with these prefixes.
        prefix = "search_query: " if query else "search_document: "
        vectors = self._client.embed(self.model_name, prefix + text)
        if len(vectors) != 1 or len(vectors[0]) != DIMENSIONS:
            raise UpstreamResponseError("The embedding model returned an unexpected result.")
        return vectors[0]


@lru_cache(maxsize=1)
def _ollama_embedder(base_url: str, cpu_only: bool) -> OllamaEmbedder:
    return OllamaEmbedder(OllamaClient(base_url, cpu_only))


def get_embedder() -> Embedder:
    provider = config.embedding_provider()
    if provider == "lexical":
        return LexicalEmbedder()
    if provider == "ollama":
        return _ollama_embedder(config.ollama_base_url(), config.ollama_cpu_only())
    raise DependencyUnavailableError(
        f"Unknown EMBEDDING_PROVIDER '{provider}'.", "AI_PROVIDER_NOT_CONFIGURED")
