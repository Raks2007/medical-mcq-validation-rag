# Status (24 December 2026)

## Completed

- Worker error `permission denied for table background_jobs` fixed in the worker. It called
  `lock_leased_job()`, an internal helper that runs with the caller's rights and needs UPDATE
  on the table. The worker now uses only the granted SECURITY DEFINER functions. No database
  permissions were changed.
- Worker runs as its own process, handles validation and indexing jobs, recovers expired
  leases, and retries failures.
- Validation results, job status, batch validation, question list and detail.
- Human review: verify, flag, reject; propose, approve, reject and apply corrections.
- React frontend: overview, questions, review, generation.
- RAG generation: retrieval, structured output, checks, provenance, stored as unverified.
- AI providers: Ollama (free, local) and Claude. Ollama (`medgemma:4b`, CPU only) has validated
  one real question; real generation is untested. Claude is tested only against simulated responses.

## Pending

- Run validation and generation with a real AI provider (Ollama must be
  installed, or Claude needs a key; AR-06).
- Replace the lexical embedder with a semantic model (AR-07). The current one matches shared
  words, not meaning. The vector size is fixed at 768 by the schema.
- Authentication and roles (AR-01). Reviewer names are self-declared, so keep the API on
  localhost until this exists.
- `POST /api/v1/ingestion`. Import still runs through `backend/scripts/import_medmcqa.py`.
- 2,608 of 5,001 stored questions have no topic in the dataset. Generation works per topic, so
  they cannot be sources.
- `docs/api/openapi.yaml` does not yet describe the implemented responses and the review
  endpoints; `/docs` on the running API does.
- Cleanup: `mcq_api` has an extra EXECUTE grant on `lock_leased_job()` that is not in the
  schema files. It is unused and can be revoked by the owner.

## Choices to confirm

- A whole-question review is stored in `validation_results` with `model_name = 'human-review'`,
  because schema V3 has no review table.
- Generation proceeds with 1 to 5 verified sources and stops when there are none (AR-10).
- A generated question is refused when its wording is 85% or more similar to a source, or
  identical to any stored question (AR-11).
