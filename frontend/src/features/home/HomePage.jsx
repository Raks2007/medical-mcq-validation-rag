import { Link } from 'react-router-dom'
import { ErrorMessage, Loading } from '../../components/Status.jsx'
import { useApi } from '../../hooks/useApi.js'
import { getOverview } from '../../services/api.js'

export function HomePage() {
  const { data, error, loading } = useApi(getOverview, 'overview')
  if (loading) return <Loading />
  if (error) return <ErrorMessage error={error} />

  const status = data.questions_by_status
  const total = Object.values(status).reduce((sum, n) => sum + n, 0)
  const notReviewed = (status.pending_validation ?? 0) - data.ai_checked_questions
  // The same questions that the test uses.
  const ready = data.ai_checked_questions + (status.validated ?? 0) + (status.corrected ?? 0)
  const cards = [
    ['Ready for tests', ready, '/test'],
    ['AI-checked', data.ai_checked_questions, '/questions?ai_checked=true'],
    ['Flagged', status.flagged ?? 0, '/questions?status=flagged'],
    ['Human verified', status.validated ?? 0, '/questions?status=validated'],
    ['Corrected by human', status.corrected ?? 0, '/questions?status=corrected'],
    ['Open corrections', data.open_corrections, '/review'],
    ['AI-generated', data.generated_questions, '/questions?source_type=generated'],
  ]
  return (
    <>
      <h2>Overview</h2>
      <p>
        The question bank holds {total.toLocaleString()} questions. They are checked in batches, and
        only checked questions are used in tests.
      </p>
      <div className="cards">
        {cards.map(([label, value, to]) => (
          <Link key={label} to={to} className="card stat">
            <strong>{value.toLocaleString()}</strong>
            <span>{label}</span>
          </Link>
        ))}
      </div>
      <p className="muted">
        <Link to="/questions?status=pending_validation&ai_checked=false">
          {notReviewed.toLocaleString()} not reviewed yet
        </Link>
        . {data.open_jobs} background jobs waiting or running. {data.indexed_questions}{' '}
        questions indexed for generation.
      </p>
    </>
  )
}
