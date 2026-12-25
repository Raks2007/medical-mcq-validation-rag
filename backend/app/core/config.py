import os
from pathlib import Path

from dotenv import load_dotenv

# Variables already set in the process environment win over backend/.env, so
# tests and deployments can point at another database without editing the file.
load_dotenv(Path(__file__).resolve().parents[2] / ".env", override=False)


def llm_provider() -> str:
    return os.getenv("LLM_PROVIDER", "mock").strip().lower()


_DEFAULT_MODELS = {"anthropic": "claude-opus-5-6", "ollama": "medgemma:4b"}


def llm_model() -> str:
    return os.getenv("LLM_MODEL", "").strip() or _DEFAULT_MODELS.get(llm_provider(), "")


def ollama_base_url() -> str:
    return os.getenv("OLLAMA_BASE_URL", "").strip() or "http://127.0.0.1:11434"


def ollama_cpu_only() -> bool:
    return os.getenv("OLLAMA_CPU_ONLY", "").strip().lower() in ("1", "true", "yes")


def embedding_provider() -> str:
    return os.getenv("EMBEDDING_PROVIDER", "").strip().lower() or "lexical"


def users_file() -> Path:
    default = Path(__file__).resolve().parents[2] / "users.json"
    return Path(os.getenv("USERS_FILE", "").strip() or default)


def cors_origins() -> list[str]:
    raw = os.getenv("CORS_ORIGINS", "http://localhost:5173,http://127.0.0.1:5173")
    return [origin.strip() for origin in raw.split(",") if origin.strip()]
