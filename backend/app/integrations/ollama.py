"""Clients for models running locally in Ollama. Free, and nothing
leaves the computer."""

import json
import logging
from typing import TypeVar

import httpx
from pydantic import BaseModel, ValidationError

from app.core.errors import DependencyUnavailableError, UpstreamResponseError

logger = logging.getLogger(__name__)

T = TypeVar("T", bound=BaseModel)

MAX_STRING_LENGTH = 1200


class OllamaClient:
    def __init__(self, base_url: str, cpu_only: bool = False,
                 transport: httpx.BaseTransport | None = None):
        self.options = {"num_gpu": 0} if cpu_only else {}  # layers on the graphics card
        # Local models can be slow, but must finish within the 10 minute job
        # lease. trust_env=False: never send local traffic through a proxy.
        self._client = httpx.Client(
            base_url=base_url, transport=transport, trust_env=False,
            timeout=httpx.Timeout(480.0, connect=3.0))

    def embed(self, model: str, text: str) -> list[list[float]]:
        return self.post("/api/embed", {
            "model": model, "input": text, "options": self.options}).get("embeddings", [])

    def post(self, path: str, body: dict) -> dict:
        try:
            response = self._client.post(path, json=body)
        except httpx.ConnectError as exc:
            raise DependencyUnavailableError(
                "Ollama is not running. Start it and try again.") from exc
        except httpx.TimeoutException as exc:
            raise DependencyUnavailableError(
                "The local AI model took too long to answer.") from exc
        except httpx.HTTPError as exc:
            raise DependencyUnavailableError("The connection to Ollama failed.") from exc
        if response.status_code == 404:
            raise DependencyUnavailableError(
                f"The model is not installed. Run: ollama pull {body['model']}",
                "AI_PROVIDER_NOT_CONFIGURED")
        if response.status_code != 200:
            logger.error("Ollama returned %s: %s", response.status_code, response.text[:500])
            raise DependencyUnavailableError("Ollama could not process the request.")
        try:
            return response.json()
        except ValueError as exc:
            raise UpstreamResponseError("Ollama returned an invalid response.") from exc


def _with_length_limits(node):
    """Cap every free-text string. Small models can repeat themselves without
    end; the cap makes Ollama close the string and go on to the next field."""
    if isinstance(node, dict):
        capped = {key: _with_length_limits(value) for key, value in node.items()}
        if capped.get("type") == "string" and "enum" not in capped and "const" not in capped:
            capped.setdefault("maxLength", MAX_STRING_LENGTH)
        return capped
    if isinstance(node, list):
        return [_with_length_limits(value) for value in node]
    return node


class OllamaLLM:
    def __init__(self, model: str, base_url: str, cpu_only: bool = False,
                 transport: httpx.BaseTransport | None = None):
        self.model_name = model
        self._client = OllamaClient(base_url, cpu_only, transport)

    def check(self) -> None:
        """Raise unless Ollama is running and has the model."""
        self._client.post("/api/show", {"model": self.model_name})

    def complete(self, system: str, prompt: str, schema: type[T]) -> T:
        json_schema = schema.model_json_schema()
        answer = self._client.post("/api/chat", {
            "model": self.model_name,
            "stream": False,
            "format": _with_length_limits(json_schema),
            "messages": [
                {"role": "system",
                 "content": f"{system}\n\nAnswer only with JSON matching this schema:\n"
                            f"{json.dumps(json_schema)}"},
                {"role": "user", "content": prompt},
            ],
            # num_predict is the last resort against endless output.
            "options": {"temperature": 0.2, "num_ctx": 8192, "num_predict": 2048,
                        **self._client.options},
        })
        if answer.get("done_reason") != "stop":
            logger.warning("unusable Ollama answer, done_reason=%s", answer.get("done_reason"))
            raise UpstreamResponseError("The local AI model did not finish its answer.")
        try:
            return schema.model_validate_json(answer["message"]["content"])
        except (ValidationError, KeyError, TypeError) as exc:
            raise UpstreamResponseError("The local AI model returned an invalid response.") from exc
