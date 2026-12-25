"""LLM integration contract and the Claude implementation."""

import logging
from functools import lru_cache
from typing import Protocol, TypeVar

import anthropic
from pydantic import BaseModel, ValidationError

from app.core import config
from app.core.errors import DependencyUnavailableError, UpstreamResponseError
from app.integrations.ollama import OllamaLLM

logger = logging.getLogger(__name__)

T = TypeVar("T", bound=BaseModel)


class LLMClient(Protocol):
    model_name: str

    def complete(self, system: str, prompt: str, schema: type[T]) -> T:
        """Return the model's answer parsed into `schema`.

        Raises UpstreamResponseError for an unusable answer and
        DependencyUnavailableError when the provider cannot be reached.
        """
        ...


class AnthropicLLM:
    def __init__(self, model: str):
        self.model_name = model
        # Two tries of at most 2 minutes stay inside the worker's job lease.
        self._client = anthropic.Anthropic(timeout=120.0, max_retries=1)
        client = self._client
        if not (client.api_key or client.auth_token or client.credentials):
            # Otherwise the SDK only fails, with a TypeError, on the first call.
            raise DependencyUnavailableError(
                "No Claude credentials found. Set ANTHROPIC_API_KEY in backend/.env and restart.",
                "AI_PROVIDER_NOT_CONFIGURED")

    def complete(self, system: str, prompt: str, schema: type[T]) -> T:
        try:
            response = self._client.beta.messages.parse(
                model=self.model_name,
                max_tokens=16000,
                system=system,
                messages=[{"role": "user", "content": prompt}],
                output_format=schema,
                output_config={"effort": "medium"},
                betas=["server-side-fallback-2026-07-01"],
                fallbacks="default",
            )
        except (ValidationError, ValueError) as exc:
            raise UpstreamResponseError("The AI provider returned an invalid response.") from exc
        except (anthropic.APIConnectionError, anthropic.RateLimitError,
                anthropic.InternalServerError) as exc:
            raise DependencyUnavailableError(
                "The AI provider is temporarily unavailable.") from exc
        except anthropic.AnthropicError as exc:
            # Bad key, no credit, unknown model: details go to the log only.
            logger.error("AI provider rejected the request: %s", exc)
            raise DependencyUnavailableError(
                "The AI provider rejected the request. Check the server configuration.") from exc

        if response.stop_reason != "end_turn" or response.parsed_output is None:
            logger.warning("unusable AI response, stop_reason=%s", response.stop_reason)
            raise UpstreamResponseError("The AI provider did not return a usable answer.")
        return response.parsed_output


@lru_cache(maxsize=1)
def _anthropic_llm(model: str) -> AnthropicLLM:
    return AnthropicLLM(model)


@lru_cache(maxsize=1)
def _ollama_llm(model: str, base_url: str, cpu_only: bool) -> OllamaLLM:
    return OllamaLLM(model, base_url, cpu_only)


def get_llm() -> LLMClient | None:
    """The configured LLM, or None when running without an AI provider."""
    provider = config.llm_provider()
    if provider == "mock":
        return None
    if provider == "anthropic":
        try:
            return _anthropic_llm(config.llm_model())
        except anthropic.AnthropicError as exc:
            logger.error("AI provider is not configured: %s", exc)
            raise DependencyUnavailableError("The AI provider is not configured.") from exc
    if provider == "ollama":
        llm = _ollama_llm(config.llm_model(), config.ollama_base_url(),
                          config.ollama_cpu_only())
        llm.check()  # cheap and local; fails before a job loses an attempt
        return llm
    raise DependencyUnavailableError(f"Unknown LLM_PROVIDER '{provider}'.")
