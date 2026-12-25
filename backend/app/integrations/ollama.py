"""LLM client for a model running locally in Ollama. Free, and nothing
leaves the computer."""

import json
import logging
from typing import TypeVar

import httpx
from pydantic import BaseModel, ValidationError

from app.core.errors import DependencyUnavailableError, UpstreamResponseError

logger = logging.getLogger(__name__)

T = TypeVar("T", bound=BaseModel)


class OllamaLLM:
    def __init__(self, model: str, base_url: str, cpu_only: bool = False,
                 transport: httpx.BaseTransport | None = None):
        self.model_name = model
        # num_predict stops a small model that starts repeating itself.
        self._options = {"temperature": 0.2, "num_ctx": 8192, "num_predict": 2048}
        if cpu_only:
            self._options["num_gpu"] = 0  # layers on the graphics card
        # Local models can be slow, but must finish within the 10 minute job
        # lease. trust_env=False: never send local traffic through a proxy.
        self._client = httpx.Client(
            base_url=base_url, transport=transport, trust_env=False,
            timeout=httpx.Timeout(480.0, connect=3.0))

    def check(self) -> None:
        """Raise unless Ollama is running and has the model."""
        self._post("/api/show", {"model": self.model_name})

    def complete(self, system: str, prompt: str, schema: type[T]) -> T:
        json_schema = schema.model_json_schema()
        answer = self._post("/api/chat", {
            "model": self.model_name,
            "stream": False,
            "format": json_schema,
            "messages": [
                {"role": "system",
                 "content": f"{system}\n\nAnswer only with JSON matching this schema:\n"
                            f"{json.dumps(json_schema)}"},
                {"role": "user", "content": prompt},
            ],
            "options": self._options,
        })
        if answer.get("done_reason") != "stop":
            logger.warning("unusable Ollama answer, done_reason=%s", answer.get("done_reason"))
            raise UpstreamResponseError("The local AI model did not finish its answer.")
        try:
            return schema.model_validate_json(answer["message"]["content"])
        except (ValidationError, KeyError, TypeError) as exc:
            raise UpstreamResponseError("The local AI model returned an invalid response.") from exc

    def _post(self, path: str, body: dict) -> dict:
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
                f"The model is not installed. Run: ollama pull {self.model_name}",
                "AI_PROVIDER_NOT_CONFIGURED")
        if response.status_code != 200:
            logger.error("Ollama returned %s: %s", response.status_code, response.text[:500])
            raise DependencyUnavailableError("Ollama could not process the request.")
        try:
            return response.json()
        except ValueError as exc:
            raise UpstreamResponseError("Ollama returned an invalid response.") from exc
