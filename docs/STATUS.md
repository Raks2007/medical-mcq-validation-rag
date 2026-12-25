# Status (25 December 2026)

## Completed

- Worker error `permission denied for table background_jobs`, fixed in the worker without changing
  database permissions.
- Validation, job status, batch validation, human review, corrections, question list and detail.
- Sign-in with roles. The reviewer's name now comes from the account.
- AI validation is blind: the model answers without seeing the marked answer, and code compares.
- RAG generation, run with the real local model (`medgemma:4b`) on a test database.
- Search by meaning with `nomic-embed-text`.
- Dataset import through the API; `docs/api/openapi.yaml` generated from the code.
- One start script, and a backup script whose output was restored and compared.

## Pending

- **Human verification.** A sample is enough, but its size is not set and only a few questions are
  verified so far. It needs a person with medical knowledge.
- **Damaged source text.** Roughly 1 in 8 stored questions lacks letters ("aery" for "artery").
  The MedMCQA file itself has these errors. They are not repaired automatically, because that would
  rewrite medical content without review.
- **Topics.** 2,608 of 5,001 questions have no topic in the dataset, so they
  are sources only when generating for a whole subject. Assigning topics needs review.
- **Hosting.** The app runs on one computer. Other users need a server and HTTPS.
- **Validation quality.** On a random sample of 50 questions, `medgemma:4b` picked the marked answer
  in 30 (60%), another answer in 19 (38%) and none in 1. Its confidence was 90% or more even when
  it differed. Do not run it on all questions: it would flag far too many. A stronger model is
  needed (`scripts/evaluate_validator.py` compares them).
- Claude has been tested only against simulated responses.
- Cleanup: `mcq_api` has an extra EXECUTE grant on `lock_leased_job()` that is not in the
  schema files. It is unused and can be revoked by the owner.

## Confirmed decisions (25 December 2026)

- The roles `user`, `reviewer` and `admin` and their permissions (AR-01).
- Reviewers may approve their own corrections (AR-02).
- Verifying a sample of the questions is enough; the rest stay marked "Not reviewed".

## Choices to confirm

- A whole-question review is stored in `validation_results` with `model_name = 'human-review'`,
  because schema V3 has no review table.
- Generation proceeds with 1 to 5 verified sources and stops when there are none (AR-10).
- A generated question is refused when its wording is 85% or more similar to a source, or
  identical to any stored question (AR-11).
