import { useEffect, useState } from 'react'
import { ErrorMessage } from '../../components/Status.jsx'
import { useAction } from '../../hooks/useApi.js'
import { useCan } from '../../hooks/useSession.js'
import { getJob, validateQuestion } from '../../services/api.js'

const VERDICTS = {
  valid: 'Looks correct',
  invalid: 'Looks wrong',
  needs_review: 'Needs human review',
  error: 'Error',
}

const TYPES = { human: 'Human review', llm: 'AI suggestion', mock: 'No AI check performed' }

export function ValidationPanel({ questionId, validation, onDone }) {
  const canValidate = useCan('validate')
  const [job, setJob] = useState(null)
  const start = useAction(validateQuestion)
  const [pollError, setPollError] = useState(null)
  const active = job?.status === 'queued' || job?.status === 'running'

  useEffect(() => {
    if (!active) return undefined
    const timer = setTimeout(async () => {
      try {
        const next = await getJob(job.job_id)
        setJob(next)
        if (next.status === 'succeeded') onDone()
      } catch (error) {
        setPollError(error)
      }
    }, 1500)
    return () => clearTimeout(timer)
  }, [active, job, onDone])

  const run = async () => {
    setPollError(null)
    const result = await start.run(questionId)
    if (result) setJob({ job_id: result.job_id, status: 'queued', attempts: 0 })
  }

  return (
    <section className="card">
      <div className="title-row">
        <h3>Validation history</h3>
        {canValidate && (
          <button type="button" onClick={run} disabled={start.busy || (active && !pollError)}>
            {active && !pollError ? 'Validating…' : 'Run validation'}
          </button>
        )}
      </div>
      <ErrorMessage error={start.error ?? pollError} />
      {active && !pollError && (
        <p className="muted" role="status">
          {job.has_error
            ? 'The last attempt failed. The job will be retried.'
            : 'Waiting for the background worker.'}
        </p>
      )}
      {job?.status === 'failed' && (
        <p className="notice notice-error" role="alert">
          Validation failed. No result was stored.
        </p>
      )}
      {validation.results.length === 0 && <p className="muted">Not validated yet.</p>}
      <ul className="list">
        {validation.results.map((r) => (
          <li key={r.validation_id} className="result">
            <strong>{VERDICTS[r.validation_status]}</strong>
            <div className="meta">
              <span className="badge">{TYPES[r.validation_details.validator_type]}</span>
              <span>{r.validation_details.reviewer ?? r.model_name}</span>
              {r.validation_details.validator_type === 'llm' && (
                <span>model confidence {Math.round(r.confidence * 100)}%</span>
              )}
              <span>{new Date(r.created_at).toLocaleString()}</span>
              {!r.is_current && <span>about version {r.validated_content_version}</span>}
            </div>
            {r.validation_details.message && <p>{r.validation_details.message}</p>}
          </li>
        ))}
      </ul>
    </section>
  )
}
