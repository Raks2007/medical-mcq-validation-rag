# Test cases

The project has **302 automated test cases**: 114 for the backend, 35 for the website and 153 for the
database. All passed on 26 December 2026. They were written with the help of an AI assistant (Claude).

| Part | Cases | Tool | Files |
|---|---|---|---|
| Backend | 114 | pytest | `backend/tests/` |
| Website | 35 | Vitest | `frontend/tests/app.test.jsx` |
| Database rules | 153 | Node.js with PGlite | `db/tests/` |

**What they prove:** the app follows its rules. **What they do not prove:** that the medical content is
correct. The tests use a stand-in AI with fixed answers, so every run gives the same result.

## How to run them

```powershell
# Website (no database needed)
npm.cmd --prefix frontend ci
npm.cmd --prefix frontend test

# Database rules (runs its own temporary database)
npm.cmd --prefix db/tests install
npm.cmd --prefix db/tests test
```

The backend tests write data, so they need a separate database whose name ends in `_test`. They refuse any
other name. See "Tests" in the [setup guide](setup.md).

## 1. Backend: 114 cases

"Cases" is the number of times a test runs with different values.

### Background worker and AI checks: 16 (`test_worker.py`)

| No. | What the test does | What must happen | Cases |
|---|---|---|---|
| W1 | The app's database account calls an internal locking function | Refused. This was the first bug in the project | 1 |
| W2 | A check runs from request to result with a stand-in AI | The job succeeds, the result is stored and the question is unchanged | 1 |
| W3 | The AI agrees with the marked answer | The result is "valid", but the question is not marked as human verified | 1 |
| W4 | The AI disagrees with the marked answer | The question is flagged and a correction is suggested; the answer stays as it was | 1 |
| W5 | The AI disagrees with a question a person verified | The question stays verified | 1 |
| W6 | The same question is checked with two different marked answers | The AI receives the same text both times, without the marked answer or explanation | 1 |
| W7 | The AI is not sure, or its confidence is low | "Needs review"; the question is not changed | 2 |
| W8 | The AI fails during a check | The job is queued again, no result is stored and the error text stays private | 1 |
| W9 | A worker finishes a job it no longer holds | Its result is undone; the real holder can still finish | 1 |
| W10 | A worker crashes in the middle of a job | The next worker takes the job over and finishes it | 1 |
| W11 | The same check is requested twice, then a batch is started | One job only; questions already checked are skipped | 1 |
| W12 | The Claude key is missing or empty | A clear error, and no job is used up | 2 |
| W13 | A batch meets old results and open suggestions | Old results are checked again; questions with an open suggestion are skipped | 1 |
| W14 | Queued checks are stopped | Waiting checks are cancelled; the running one finishes | 1 |

### Human review and corrections: 9 (`test_review.py`)

| No. | What the test does | What must happen | Cases |
|---|---|---|---|
| R1 | A person verifies a question | It becomes verified, the reviewer's name is recorded and it is indexed for search | 1 |
| R2 | A person flags or rejects a question | The status changes to flagged or rejected | 2 |
| R3 | A correction is suggested, approved and applied | The question changes only at the last step, and the old version is kept | 1 |
| R4 | A rejected correction is approved afterwards | Refused; the rejection is final | 1 |
| R5 | Two corrections exist and one is applied | The other is marked as superseded | 1 |
| R6 | A review uses an old version, a false reviewer name or no real change | Refused with a clear reason | 1 |
| R7 | The app's database account tries to skip the review steps | The database refuses | 1 |
| R8 | Corrections are filtered by who suggested them | Human and AI suggestions are listed separately | 1 |

### Question generation (RAG): 42 (`test_generation.py`)

| No. | What the test does | What must happen | Cases |
|---|---|---|---|
| G1 | A question is generated from a topic with checked and unchecked questions | Exactly 5 checked sources are used, and the result is stored as unverified | 1 |
| G2 | Two different keywords are used | The question closest to the keyword is the first source | 1 |
| G3 | The topic has no checked question | Refused before the AI is asked | 1 |
| G4 | The answer is a near-copy, has duplicate options or is incomplete, or the AI fails | Nothing is stored; a safe reason is shown | 5 |
| G5 | No AI is set up | "Unavailable" is reported | 1 |
| G6 | A whole subject is chosen | Questions without a topic are used too | 1 |
| G7 | Sources include AI-checked questions | They are used and labelled as not human verified | 1 |
| G8 | An AI-checked question is changed | It is no longer AI-checked | 1 |
| G9 | A person flags an AI-checked question | It is no longer a source | 1 |
| G10 | The AI agrees with a generated question | It still never becomes a source | 1 |
| G11 | The AI agrees with a question that has an open human suggestion | The person's doubt wins until it is decided | 1 |
| G12 | The first answer cannot be used | The AI is asked once more, and the good answer is stored | 1 |
| G13 | The first answer is about something else than the keyword | The AI is asked once more; if that fails too, a warning is given | 1 |
| G14 | The explanation starts with an answer letter, such as "Ans. A:" | The letter is removed | 8 |
| G15 | The explanation repeats the option first | The repetition is removed | 1 |
| G16 | The explanation starts with the word "A" | It is kept | 1 |
| G17 | The keyword has no related source | This is reported | 1 |
| G18 | No keyword is given, several times | The sources vary | 1 |
| G19 | The keyword is only "???" or "the" | A clear reason is shown | 2 |
| G20 | Questions with and without the keyword are compared | The app recognises whether the keyword was used, also for "MI" | 6 |
| G21 | The AI repeats an earlier generated question with a small change | Refused | 1 |
| G22 | A person waits for a question while checks are queued | The person comes first | 1 |
| G23 | Six requests are made at once | Five are accepted, the sixth is refused | 1 |
| G24 | Generation fails | It is not repeated without the person asking | 1 |
| G25 | An unknown request number is opened | "Not found" | 1 |

### Requests and AI connections: 8 (`test_api.py`)

| No. | What the test does | What must happen | Cases |
|---|---|---|---|
| P1 | Unknown pages, wrong values and duplicate questions are sent | A clear error that reveals nothing internal | 1 |
| P2 | Questions are filtered, searched for "100%" and paged | Exact matches and correct totals | 1 |
| P3 | The health page and overview are opened | The database is connected and the numbers are shown | 1 |
| P4 | The database cannot be reached | A clear "unavailable" error | 1 |
| P5 | Claude gives good, broken, refused and cut-off answers (simulated) | Only good answers are accepted | 1 |
| P6 | Ollama gives good and broken answers (simulated) | Only good answers are accepted | 1 |
| P7 | Ollama is off, slow or misses the model | The message says what is wrong | 1 |
| P8 | Ollama is chosen in the settings | It is checked before use | 1 |

### Sign-in and roles: 8 (`test_auth.py`)

| No. | What the test does | What must happen | Cases |
|---|---|---|---|
| S1 | Every data address is opened without signing in | Refused every time | 1 |
| S2 | A sign-in token is changed, or the password or account changes | The old session no longer works | 1 |
| S3 | A session has expired | The person must sign in again | 1 |
| S4 | A wrong password, an unknown name and too many attempts | The same message for both, then a temporary block | 1 |
| S5 | User, reviewer and admin try the same actions | Each role can do only what it is allowed to do | 1 |
| S6 | An account has no name, a wrong role or a short password | Refused; stored passwords are not readable | 1 |
| S7 | Nobody has an account yet | This is explained | 1 |
| S8 | Text is turned into numbers (an embedding) | 768 numbers; any other size is refused | 1 |

### Internet safety: 17 (`test_security.py`)

| No. | What the test does | What must happen | Cases |
|---|---|---|---|
| I1 | A visitor opens one of four internal pages | "Not found", although it works on the computer itself | 4 |
| I2 | A visitor uses http instead of https | Redirected to https | 1 |
| I3 | The security headers are read | All are present | 1 |
| I4 | A very large request is sent, also with a hidden size | Refused | 1 |
| I5 | A stranger guesses the owner's password too often | The stranger is blocked; the owner can still sign in | 1 |
| I6 | Many names or many addresses are used for guessing | Blocked after 20 per address and 50 per account | 1 |
| I7 | One person signs in successfully 22 times | Never blocked | 1 |
| I8 | Too many password checks run at once | The next one is refused | 1 |
| I9 | The visitor's address is read from four kinds of request | Only the tunnel is believed | 4 |
| I10 | Files outside the website folder are requested | "Not found", and the files are not even looked at | 1 |
| I11 | Impossible numbers and characters are sent | Refused without a server error | 1 |

### Taking a test: 11 (`test_quiz.py`)

| No. | What the test does | What must happen | Cases |
|---|---|---|---|
| Q1 | A user starts a test | No answer, explanation, subject or topic is sent | 1 |
| Q2 | Checked, unchecked and flagged questions exist | Only checked ones are used; answers of the others cannot be fetched | 1 |
| Q3 | An AI-checked question is used | It is labelled as not human verified | 1 |
| Q4 | A right, a wrong and an empty answer are sent | The score is 1 of 3, with the right answers and explanations | 1 |
| Q5 | A question changes during the test | It is not marked | 1 |
| Q6 | The length is chosen, or no question is ready | The right number of questions, or a clear message | 1 |
| Q7 | Empty, invalid, repeated or too many answers are sent | Refused | 4 |
| Q8 | A user opens reviewer pages directly | Refused every time | 1 |

### Import and website files: 3 (`test_ingestion.py`)

| No. | What the test does | What must happen | Cases |
|---|---|---|---|
| D1 | The dataset is imported in parts, then again | It continues where it stopped, skips incomplete rows and changes nothing already stored | 1 |
| D2 | The dataset file is missing | "Not found" | 1 |
| D3 | The website is opened and reloaded | It loads; files outside it cannot be opened | 1 |

## 2. Website: 35 cases

These run the real pages with a simulated backend. Each line is what must be true.

### Sign-in and messages: 6

- **F1** A wrong password shows the message and keeps the sign-in page.
- **F2** Signing in opens the app and sends the token with every request.
- **F3** An expired session returns to the sign-in page.
- **F4** A stopped backend is explained instead of showing a blank page.
- **F5** An unknown address shows a message.
- **F6** Signing out returns to the sign-in page.

### Home and menu: 4

- **F7** The home page leads with ready questions and still shows the unreviewed ones.
- **F8** The menu shows how many suggestions wait, and follows the work.
- **F9** Every menu entry and every step on the home page opens its page.
- **F10** Subjects that can be used are listed first.

### Questions and review: 12

- **F11** An AI-checked question is labelled, and never as verified.
- **F12** A reviewer sees the review controls and can also take a test.
- **F13** Verifying sends the version the reviewer looked at.
- **F14** A correction sends only what changed.
- **F15** Applying a correction asks for confirmation first.
- **F16** Suggestions can be filtered by who made them.
- **F17** Going back from a question keeps the filters and starts at the top.
- **F18** Going back from a suggestion returns to the same review list.
- **F19** Filters can be cleared at once.
- **F20** A longer list can be paged.
- **F21** A single AI check runs and reloads the question.
- **F22** Flagging, rejecting and deciding a suggestion send the choice.

### AI checks: 2

- **F23** The AI-checked filter and the batch size depend on the choices.
- **F24** Running checks show progress and can be stopped.

### Taking a test: 5

- **F25** A user sees only the test: no menu, subjects, topics or other pages.
- **F26** Answers are kept while moving, sent once, and then explained.
- **F27** A failed submission keeps the answers.
- **F28** An empty question bank is explained.
- **F29** The numbers in a test jump to a question and show what is answered.

### Generation: 6

- **F30** A subject without sources cannot be used to generate.
- **F31** A generated question shows its warning and labels each source.
- **F32** A failed generation shows why and lets the person try again.
- **F33** The review page leads to generated questions that wait for a person.
- **F34** A generation request that is refused at once shows why.
- **F35** A broken connection does not end the wait for a generated question.

## 3. Database rules: 153 cases

These check that the database itself refuses invalid changes, even if the program has a mistake. They are
kept in the wording of the test output. `mcq_app` is the app's limited database account, "owner" is the
account that manages the database, and a "lease" is the time a worker may hold a job.
"(refused)" means that the database must refuse the action.

### Basic structure: 17 (`test_schema_v1.mjs`)

- **V1-1** reference data
- **V1-2** question + 4 options in one txn
- **V1-3** question without options (refused)
- **V1-4** single choice with two correct (refused)
- **V1-5** deleting an option (refused)
- **V1-6** topic from another subject (refused)
- **V1-7** duplicate MedMCQA id (refused)
- **V1-8** generation request + generated question + reference
- **V1-9** self reference (refused)
- **V1-10** embeddings + HNSW search
- **V1-11** duplicate embedding (same q/model/type) (refused)
- **V1-12** validation result with pending correction
- **V1-13** pending correction with nothing suggested (refused)
- **V1-14** enqueue jobs
- **V1-15** running job without lock owner (refused)
- **V1-16** the waiting job with the highest priority is claimed first
- **V1-17** cascade delete of question cleans children

### Versions, history, corrections and jobs: 72 (`test_schema_v2.mjs`)

- **V2-1** insert question + options (app passes a bogus hash)
- **V2-2** version starts at 1 regardless of app value
- **V2-3** DB hash matches independent reference implementation
- **V2-4** bogus app-supplied hash was overwritten
- **V2-5** content change without revision rejected at COMMIT
- **V2-6** revision written AFTER the change does not count (refused)
- **V2-7** revision + stem, option and answer changes in one txn
- **V2-8** several changes in one transaction bump the version once
- **V2-9** hash after option edits matches reference
- **V2-10** revision captured full previous state incl. options
- **V2-11** status-only update
- **V2-12** status change does not bump version
- **V2-13** find_stale_question_hashes() is empty
- **V2-14** TRUNCATE question_options refused
- **V2-15** source_type is immutable (refused)
- **V2-16** active embedding for current version
- **V2-17** embedding from old version rejected
- **V2-18** embedding with right version but wrong hash rejected
- **V2-19** re-embed same version (new model run)
- **V2-20** previous vector kept as history, exactly one active
- **V2-21** reactivating historical embedding refused
- **V2-22** changing a vector in place refused
- **V2-23** partial unique index blocks a 2nd active row even with the trigger disabled
- **V2-24** partial HNSW index used for active-only search
- **V2-25** content change (with revision)
- **V2-26** content change retired the active embedding
- **V2-27** content change enqueued one re-embed job with targets
- **V2-28** validation with wrong hash rejected
- **V2-29** late validation of an older recorded version accepted
- **V2-30** two validations of current version suggesting corrections
- **V2-31** pending corrections auto-created, unknown keys dropped
- **V2-32** UPDATE validation_results refused
- **V2-33** DELETE validation_results refused
- **V2-34** apply before approval refused
- **V2-35** pending (refused)
- **V2-36** approve both
- **V2-37** apply returns applied
- **V2-38** question, options and answer updated; version bumped once
- **V2-39** revision linked to correction+validation with pre-change snapshot
- **V2-40** other approved correction on old version auto-superseded superseded by correction 1
- **V2-41** superseded correction cannot be applied
- **V2-42** applied correction is final (refused)
- **V2-43** revisions are immutable (refused)
- **V2-44** corrections cannot be deleted
- **V2-45** question with audit history cannot be hard-deleted
- **V2-46** hashes still consistent
- **V2-47** generated question + reference to source version
- **V2-48** generated question without generation request rejected
- **V2-49** generated question as RAG source rejected
- **V2-50** non-generated question as the generated side rejected
- **V2-51** duplicate reference rejected
- **V2-52** reference with fabricated source version rejected
- **V2-53** UPDATE reference refused
- **V2-54** DELETE reference refused
- **V2-55** deleting the generated question refused (RESTRICT)
- **V2-56** deleting the generation request refused (RESTRICT)
- **V2-57** claim picks highest priority, issues lease
- **V2-58** running job is not claimable again
- **V2-59** heartbeat with token renews lease
- **V2-60** heartbeat with wrong token (refused)
- **V2-61** direct UPDATE to succeeded without token (refused)
- **V2-62** recovery cannot steal a live lease
- **V2-63** expired lease recovered to queued
- **V2-64** worker-2 reclaims, attempts counted
- **V2-65** old worker-1 completing (with its side effects) is rolled back
- **V2-66** stale worker's side effects rolled back
- **V2-67** old worker-1 heartbeat after reassignment (refused)
- **V2-68** failure on last attempt is terminal
- **V2-69** terminal job is frozen (refused)
- **V2-70** retryable failure re-queued with backoff
- **V2-71** non-blank worker id required (refused)
- **V2-72** FK SET NULL still allowed on terminal job

### Permissions and protection against misuse: 64 (`test_schema_v3.sql`)

- **V3-1** setup: four questions at content_version 1 (inserted as mcq_app)
- **V3-2** standalone revision insertion is rejected at commit
- **V3-3** standalone revision left nothing behind
- **V3-4** content change without a valid revision is rejected at commit
- **V3-5** revision written after the change is rejected
- **V3-6** two revisions for one change are rejected
- **V3-7** revision linked to a correction outside apply_question_correction is rejected
- **V3-8** one logical change = exactly one version increment and one revision
- **V3-9** revision snapshot is the state immediately before the change
- **V3-10** hashes consistent after manual change
- **V3-11** validations opened four pending corrections (definer trigger; mcq_app cannot insert corrections)
- **V3-12** mcq_app cannot UPDATE question_corrections directly
- **V3-13** approved correction cannot be re-approved / re-decided
- **V3-14** rejected correction cannot be re-decided
- **V3-15** pending proposal edit refused once approved
- **V3-16** approved correction metadata (decided_by) cannot be modified, even by owner
- **V3-17** approved correction metadata (decided_at backdating) cannot be modified
- **V3-18** approved
- **V3-19** rejected correction metadata (decision_note) cannot be modified
- **V3-20** rejected correction cannot be re-approved
- **V3-21** approved
- **V3-22** cross-question applied revision assignment is rejected
- **V3-23** apply_question_correction returns applied
- **V3-24** a logical correction causes exactly one version increment
- **V3-25** applied revision belongs to the correction and the same question
- **V3-26** applied correction cannot be applied twice
- **V3-27** correction whose content already matches returns no_change
- **V3-28** no_change leaves no revision and no version increment
- **V3-29** replacement retires the previous embedding (as mcq_app)
- **V3-30** correction on an embedded question applies (as mcq_app)
- **V3-31** content change retires embeddings and enqueues a re-embed job (as mcq_app)
- **V3-32** mcq_app cannot delete historical embeddings
- **V3-33** mcq_app cannot reactivate a historical embedding
- **V3-34** owner (maintenance) can still purge historical embeddings
- **V3-35** references written in the generating transaction are accepted
- **V3-36** references added in a later transaction are rejected
- **V3-37** mcq_app cannot delete references
- **V3-38** new validation without a content version is rejected
- **V3-39** mcq_app cannot TRUNCATE audit tables
- **V3-40** even the owner cannot TRUNCATE audit tables (trigger)
- **V3-41** mcq_app cannot UPDATE background_jobs directly
- **V3-42** mcq_app cannot mark a job succeeded directly
- **V3-43** mcq_app cannot insert a job that is already running
- **V3-44** mcq_app cannot DELETE jobs
- **V3-45** heartbeat within the lease succeeds
- **V3-46** expired worker cannot heartbeat
- **V3-47** expired worker cannot complete
- **V3-48** expired worker cannot fail the job
- **V3-49** expired worker cannot cancel the job
- **V3-50** expired job is still running with its attempt count until recovered
- **V3-51** recovery re-queues the expired job
- **V3-52** worker-2 reclaimed the same job with a new token and attempt 2
- **V3-53** stale worker-1 cannot heartbeat the reclaimed job
- **V3-54** stale worker-1 cannot complete the reclaimed job
- **V3-55** stale worker-1 side effects rolled back with it
- **V3-56** stale worker-1 cannot fail the reclaimed job
- **V3-57** stale token presented on a direct UPDATE (owner session) is rejected
- **V3-58** recovery cannot take a live lease
- **V3-59** current lease holder completes the job
- **V3-60** non-retryable failure is terminal
- **V3-61** terminal job cannot be cancelled
- **V3-62** queued job can be cancelled through the API
- **V3-63** deleting an unaudited question cascades its embeddings and nulls the terminal job FK
- **V3-64** a question with audit history still cannot be deleted

## 4. Checks by hand

| Check | Result |
|---|---|
| 50 Skin questions checked by the real AI (`medgemma:4b`) | 34 matched the marked answer, 14 were flagged, 2 were unsure |
| 50 random questions checked by the real AI | 30 matched the marked answer (60%), 19 differed, 1 had no answer |
| Attacks on a copy of the app | Internal pages, very large requests and password guessing are blocked |
| Temporary public link | The page loads; no data is visible without signing in |
| Pages in a real browser | Found one mistake that the tests had missed: a blank page after changing pages. It was fixed, and the tests now catch it |

## 5. Known limits

- The AI can be wrong, also when it agrees with the dataset. AI-checked does not mean medically correct.
- Generated questions need a person with medical knowledge before they are used in a test.
- Claude as the AI provider has been tested only with simulated answers.
- The tests do not measure how the app behaves with many users at the same time.
