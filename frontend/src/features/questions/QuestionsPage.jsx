import { useState } from 'react'
import { Link, useLocation, useSearchParams } from 'react-router-dom'
import { Pager } from '../../components/Pager.jsx'
import { ErrorMessage, Loading, StatusBadge } from '../../components/Status.jsx'
import { useAction, useApi } from '../../hooks/useApi.js'
import { useCan } from '../../hooks/useSession.js'
import { listQuestions, listSubjects, validateBatch } from '../../services/api.js'
import { CheckProgress } from './CheckProgress.jsx'

const LIMIT = 20

export function QuestionsPage() {
  const canValidate = useCan('validate')
  const [params, setParams] = useSearchParams()
  const location = useLocation()
  const back = { to: `/questions${location.search}`, label: 'Question bank' }
  const [search, setSearch] = useState(params.get('search') ?? '')
  // Counts the clicks too, so that a second batch refreshes the progress.
  const [queued, setQueued] = useState({ count: null, clicks: 0 })
  const batchSize = params.get('subject_id') ? 100 : 10
  const offset = Number(params.get('offset')) || 0
  const query = {
    status: params.get('status'),
    subject_id: params.get('subject_id'),
    source_type: params.get('source_type'),
    ai_checked: params.get('ai_checked'),
    search: params.get('search'),
    limit: LIMIT,
    offset,
  }
  const subjects = useApi(listSubjects, 'subjects')
  const questions = useApi(() => listQuestions(query), JSON.stringify(query))
  const batch = useAction(validateBatch)

  const setFilter = (changes) => {
    const next = new URLSearchParams(params)
    next.delete('offset')
    for (const [key, value] of Object.entries(changes)) {
      if (value) next.set(key, value)
      else next.delete(key)
    }
    setParams(next)
  }

  const startBatch = async () => {
    const result = await batch.run({
      limit: batchSize,
      ...(query.subject_id ? { subject_id: Number(query.subject_id) } : {}),
    })
    if (result) setQueued((q) => ({ count: result.queued, clicks: q.clicks + 1 }))
  }

  return (
    <>
      <div className="title-row">
        <h2>Question bank</h2>
        {canValidate && (
          <button type="button" onClick={startBatch} disabled={batch.busy}>
            {query.subject_id ? 'AI-check up to 100 in this subject' : 'AI-check next 10'}
          </button>
        )}
      </div>
      <ErrorMessage error={batch.error} />
      {queued.count === 0 && (
        <div className="notice" role="status">
          Every question here has already been checked, or is being checked.
        </div>
      )}
      {canValidate && <CheckProgress refresh={queued.clicks} onProgress={questions.reload} />}
      <form
        className="filters"
        onSubmit={(e) => {
          e.preventDefault()
          setFilter({ search: search.trim() })
        }}
      >
        <label className="field">
          Status
          <select
            value={query.ai_checked === 'true' ? 'ai_checked' : (query.status ?? '')}
            onChange={(e) =>
              setFilter(
                e.target.value === 'ai_checked'
                  ? { status: '', ai_checked: 'true' }
                  : {
                      status: e.target.value,
                      ai_checked: e.target.value === 'pending_validation' ? 'false' : '',
                    },
              )
            }
          >
            <option value="">All</option>
            <option value="pending_validation">Not reviewed</option>
            <option value="ai_checked">AI-checked</option>
            <option value="flagged">Flagged</option>
            <option value="validated">Human verified</option>
            <option value="corrected">Corrected by human</option>
            <option value="rejected">Rejected</option>
          </select>
        </label>
        <label className="field">
          Subject
          <select
            value={query.subject_id ?? ''}
            onChange={(e) => setFilter({ subject_id: e.target.value })}
          >
            <option value="">All</option>
            {subjects.data?.items.map((s) => (
              <option key={s.subject_id} value={s.subject_id}>
                {s.name} ({s.question_count})
              </option>
            ))}
          </select>
        </label>
        <label className="field">
          Source
          <select
            value={query.source_type ?? ''}
            onChange={(e) => setFilter({ source_type: e.target.value })}
          >
            <option value="">All</option>
            <option value="medmcqa">MedMCQA</option>
            <option value="generated">AI-generated</option>
          </select>
        </label>
        <label className="field grow">
          Search question text
          <input value={search} onChange={(e) => setSearch(e.target.value)} maxLength={200} />
        </label>
        <button type="submit">Search</button>
        {[...params.keys()].some((key) => key !== 'offset') && (
          <button
            type="button"
            className="secondary"
            onClick={() => {
              setSearch('')
              setParams({})
            }}
          >
            Clear filters
          </button>
        )}
      </form>

      <ErrorMessage error={subjects.error ?? questions.error} />
      {questions.loading && <Loading />}
      {questions.data?.total === 0 && <p className="muted">No questions match.</p>}
      {questions.data?.total > 0 && (
        <p className="muted">{questions.data.total.toLocaleString()} questions</p>
      )}
      {questions.data?.items.length > 0 && (
        <ul className="list">
          {questions.data.items.map((q) => (
            <li key={q.question_id} className="card">
              <Link to={`/questions/${q.question_id}`} state={{ back }}>{q.question_text}</Link>
              <div className="meta">
                <StatusBadge status={q.status} aiChecked={q.is_ai_checked} />
                {q.source_type === 'generated' && <span className="badge">AI-generated</span>}
                <span>{q.subject_name} · {q.topic_name ?? 'no topic'}</span>
                <span>#{q.question_id}</span>
              </div>
            </li>
          ))}
        </ul>
      )}
      {questions.data && (
        <Pager
          offset={offset}
          limit={LIMIT}
          total={questions.data.total}
          onChange={(value) => {
            const next = new URLSearchParams(params)
            next.set('offset', value)
            setParams(next)
          }}
        />
      )}
    </>
  )
}
