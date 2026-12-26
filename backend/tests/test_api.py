import json

import anthropic
import httpx
import httpx2
import pytest
from pydantic import BaseModel

from app.core.errors import DependencyUnavailableError, UpstreamResponseError
from app.integrations.llm import AnthropicLLM, get_llm
from app.integrations.ollama import OllamaLLM


def test_errors_use_the_envelope_and_leak_nothing(client, make_question, topic):
    assert client.get("/api/v1/questions/999999999").json()["error"]["code"] \
        == "RESOURCE_NOT_FOUND"
    assert client.get("/api/v1/jobs/999999999").status_code == 404
    assert client.get("/api/v1/subjects/999999999/topics").status_code == 404
    assert client.get("/nope").json()["error"]["code"] == "RESOURCE_NOT_FOUND"
    assert client.get("/api/v1/questions/abc").json()["error"]["code"] == "INVALID_REQUEST"

    question = {
        "external_id": "dup", "dataset_split": "train", "question_text": "Q?",
        "subject_id": 999999999,
        "options": [{"option_label": k, "option_text": k, "is_correct": k == "A"}
                    for k in "ABCD"],
    }
    response = client.post("/questions/", json=question)
    assert response.status_code == 422 and "constraint" not in response.text
    question |= {"subject_id": topic[0], "external_id": f"dup-{topic[0]}"}
    assert client.post("/questions/", json=question).status_code == 200
    assert client.post("/questions/", json=question).status_code == 409


def test_list_filters_and_literal_search(client, make_question, topic):
    make_question("Dose is 100% of normal?")
    make_question("Dose is 100 mg?")
    result = client.get("/api/v1/questions/", params={
        "subject_id": topic[0], "search": "100%"}).json()
    assert result["total"] == 1
    page = client.get("/api/v1/questions/", params={"subject_id": topic[0], "limit": 1}).json()
    assert page["total"] == 2 and len(page["items"]) == 1
    topics = client.get(f"/api/v1/subjects/{topic[0]}/topics").json()["items"]
    assert (topics[0]["question_count"], topics[0]["verified_count"]) == (2, 0)


def test_health_and_overview(client):
    assert client.get("/db-health").json()["status"] == "connected"
    assert client.get("/api/v1/overview").json()["questions_by_status"]


def test_db_health_reports_failure(client, monkeypatch):
    monkeypatch.setenv("DB_PORT", "1")
    assert client.get("/db-health").status_code == 503
    assert client.get("/api/v1/overview").json()["error"]["code"] == "DATABASE_UNAVAILABLE"


class Answer(BaseModel):
    text: str


def claude(status, body):
    """The real SDK client on a fake transport: no network, no key."""
    llm = AnthropicLLM.__new__(AnthropicLLM)
    llm.model_name = "claude-opus-5-6"
    llm._client = anthropic.Anthropic(
        api_key="test", base_url="http://test.invalid", max_retries=0,
        http_client=httpx2.Client(transport=httpx2.MockTransport(
            lambda request: httpx2.Response(status, json=body))))
    return llm


def message(text, stop_reason="end_turn"):
    return {"id": "m", "type": "message", "role": "assistant", "model": "claude-opus-5-6",
            "content": [{"type": "text", "text": text}] if text else [],
            "stop_reason": stop_reason, "stop_sequence": None,
            "usage": {"input_tokens": 1, "output_tokens": 1}}


def test_claude_client_maps_responses():
    assert claude(200, message('{"text": "hi"}')).complete("s", "p", Answer).text == "hi"
    for body in (message('{"text": "h'), message('{"no": 1}'), message("", "refusal"),
                 message('{"text": "hi"}', "max_tokens")):
        with pytest.raises(UpstreamResponseError):
            claude(200, body).complete("s", "p", Answer)
    error = {"type": "error", "error": {"type": "x", "message": "secret detail"}}
    for status in (400, 401, 429, 500):
        with pytest.raises(DependencyUnavailableError) as raised:
            claude(status, error).complete("s", "p", Answer)
        assert "secret" not in str(raised.value)


def ollama(handler, cpu_only=False):
    return OllamaLLM("m", "http://test.invalid", cpu_only, httpx.MockTransport(handler))


def ollama_answer(content, done_reason="stop"):
    return lambda request: httpx.Response(
        200, json={"message": {"content": content}, "done_reason": done_reason})


def test_ollama_client_maps_responses():
    seen = {}

    def handler(request):
        seen.update(path=request.url.path, body=json.loads(request.content))
        return ollama_answer('{"text": "hi"}')(request)

    assert ollama(handler).complete("s", "p", Answer).text == "hi"
    assert seen["path"] == "/api/chat" and seen["body"]["stream"] is False
    assert seen["body"]["format"]["properties"]["text"]["maxLength"] == 1200
    assert "num_gpu" not in seen["body"]["options"]
    ollama(handler, cpu_only=True).complete("s", "p", Answer)
    assert seen["body"]["options"]["num_gpu"] == 0

    for bad in (ollama_answer("not json"), ollama_answer('{"no": 1}'),
                ollama_answer('{"text": "hi"}', "length"),
                lambda request: httpx.Response(200, text="oops")):
        with pytest.raises(UpstreamResponseError):
            ollama(bad).complete("s", "p", Answer)


def test_ollama_problems_are_explained():
    def refused(request):
        raise httpx.ConnectError("refused")

    def slow(request):
        raise httpx.ReadTimeout("slow")

    for handler, text in ((refused, "not running"), (slow, "too long"),
                          (lambda r: httpx.Response(404, json={}), "ollama pull m"),
                          (lambda r: httpx.Response(500, text="secret"), "could not process")):
        with pytest.raises(DependencyUnavailableError, match=text):
            ollama(handler).check()


def test_ollama_provider_is_selected_and_checked_first(monkeypatch):
    monkeypatch.setenv("LLM_PROVIDER", "ollama")
    monkeypatch.setenv("LLM_MODEL", "")
    monkeypatch.setenv("OLLAMA_BASE_URL", "http://127.0.0.1:9")
    with pytest.raises(DependencyUnavailableError, match="not running"):
        get_llm()
    monkeypatch.setattr(OllamaLLM, "check", lambda self: None)
    assert get_llm().model_name == "medgemma:4b"
