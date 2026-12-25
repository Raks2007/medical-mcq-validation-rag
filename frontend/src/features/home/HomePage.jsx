import { Link } from 'react-router-dom'
import { ErrorMessage, Loading } from '../../components/Status.jsx'
import { useApi } from '../../hooks/useApi.js'
import { getOverview } from '../../services/api.js'

export function HomePage() {
  const { data, error, loading } = useApi(getOverview, 'overview')
  if (loading) return <Loading />
  if (error) return <ErrorMessage error={error} />

  const status = data.questions_by_status
  const cards = [
    ['Not reviewed', status.pending_validation ?? 0, '/questions?status=pending_validation'],
    ['Flagged', status.flagged ?? 0, '/questions?status=flagged'],
    ['Human verified', status.validated ?? 0, '/questions?status=validated'],
    ['Corrected by human', status.corrected ?? 0, '/questions?status=corrected'],
    ['Open corrections', data.open_corrections, '/review'],
    ['AI-generated', data.generated_questions, '/questions?source_type=generated'],
  ]
  return (
    <>
      <h2>Overview</h2>
      <div className="cards">
        {cards.map(([label, value, to]) => (
          <Link key={label} to={to} className="card stat">
            <strong>{value.toLocaleString()}</strong>
            <span>{label}</span>
          </Link>
        ))}
      </div>
      <p className="muted">
        {data.open_jobs} background jobs waiting or running. {data.indexed_questions} verified
        questions indexed for generation.
      </p>
    </>
  )
}
