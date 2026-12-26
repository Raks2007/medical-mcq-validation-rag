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
- AI-checked questions as sources, tried with the real model on a copy of the data: of 50 Skin
  questions, 34 matched the marked answer, 14 were flagged and 2 were unsure.
- A test for users: random checked questions, marked on the server. Scores are not stored.
- Batch checks show their progress and can be stopped. Suggestions can be filtered by who made them.
- Easier navigation: Home lists the four steps in working order, the menu shows how many
  suggestions wait, and going back from a question keeps the filters.
- Temporary public link with `scripts/share.ps1`, checked from outside with a copy of the data.
- Prepared for the internet: limits on sign-ins and request size, security headers,
  HTTPS only, internal pages kept local, and generation in the background worker.
- Automated tests: 114 for the backend, 35 for the website, 153 for the database rules.
  They are listed in `docs/TEST_CASES.md`.
- One start script, and a backup script whose output was restored and compared.

## Pending

- **AI checks.** Sources for generation come from AI-checked or human-verified questions. Few
  questions are checked so far; it takes about 24 seconds each, so run it one subject at a time.
- **Human verification** is optional for sources. AI-suggested corrections and generated questions
  still need a person with medical knowledge.
- **Damaged source text.** Roughly 1 in 8 stored questions lacks letters ("aery" for "artery").
  The MedMCQA file itself has these errors. They are not repaired automatically, because that would
  rewrite medical content without review.
- **Topics.** 2,608 of 5,001 questions have no topic in the dataset, so they
  are sources only when generating for a whole subject. Assigning topics needs review.
- **Hosting.** The app runs on one computer. The public link is temporary and works only while that
  computer is on; permanent use needs a server.
- **Validation quality.** On a random sample of 50 questions, `medgemma:4b` picked the marked answer
  in 30 (60%), another answer in 19 (38%) and none in 1. Its confidence was 90% or more even when
  it differed. So expect about 4 in 10 checked questions to be flagged, many without good reason,
  and some AI-checked answers to be wrong. A stronger model would do better
  (`scripts/evaluate_validator.py` compares them).
- Claude has been tested only against simulated responses.
- Cleanup: `mcq_api` has an extra EXECUTE grant on `lock_leased_job()` that is not in the
  schema files. It is unused and can be revoked by the owner.

## Confirmed decisions (25 December 2026)

- The roles `user`, `reviewer` and `admin` and their permissions (AR-01). Later that day the
  project owner limited users to taking MCQ tests, without subjects, topics or generation.
- Reviewers may approve their own corrections (AR-02).
- Verifying a sample of the questions is enough; the rest are not human verified.
- Questions may be sources without human review if the AI, not shown the marked answer, chose the
  same one. They are labelled "AI-checked", never "verified". Decided by the project owner; the
  mentor still has to be told.

## Choices to confirm

- A whole-question review is stored in `validation_results` with `model_name = 'human-review'`,
  because schema V3 has no review table.
- Generation proceeds with 1 to 5 sources and stops when there are none (AR-10). It warns when no
  source is close to the keyword (similarity below 0.6, measured on a few Skin keywords only) and
  when the question does not name the keyword.
- A generated question is refused when its wording is 85% or more similar to a source or an
  earlier generated question of the subject, or identical to any stored question (AR-11).
