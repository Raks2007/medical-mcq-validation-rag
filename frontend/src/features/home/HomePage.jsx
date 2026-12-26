import { Link } from 'react-router-dom'
import { ErrorMessage, Loading } from '../../components/Status.jsx'
import { useApi } from '../../hooks/useApi.js'
import { getOverview } from '../../services/api.js'

const NOT_REVIEWED = '/questions?status=pending_validation&ai_checked=false'

export function HomePage() {
  const { data, error, loading } = useApi(getOverview, 'overview')
  if (loading) return <Loading />
  if (error) return <ErrorMessage error={error} />

  const status = data.questions_by_status
  const total = Object.values(status).reduce((sum, n) => sum + n, 0)
  const notReviewed = (status.pending_validation ?? 0) - data.ai_checked_questions
  // The same questions that the test uses.
  const ready = data.ai_checked_questions + (status.validated ?? 0) + (status.corrected ?? 0)
  const steps = [
    ['Check questions', NOT_REVIEWED, 'Choose a subject and let the AI answer its questions.',
      `${notReviewed.toLocaleString()} not reviewed yet`],
    ['Review suggestions', '/review', 'Decide where the AI and the marked answer differ.',
      `${data.open_corrections.toLocaleString()} waiting for a decision`],
    ['Generate a question', '/generate', 'Write a new question from checked ones.',
      `${data.indexed_questions.toLocaleString()} indexed as sources`],
    ['Take a test', '/test', 'See what users see.', `${ready.toLocaleString()} ready for tests`],
  ]
  const cards = [
    ['Ready for tests', ready, '/test'],
    ['AI-checked', data.ai_checked_questions, '/questions?ai_checked=true'],
    ['Human verified', status.validated ?? 0, '/questions?status=validated'],
    ['Corrected by human', status.corrected ?? 0, '/questions?status=corrected'],
    ['Flagged', status.flagged ?? 0, '/questions?status=flagged'],
    ['AI-generated', data.generated_questions, '/questions?source_type=generated'],
  ]
  return (
    <>
      <h2>{ready.toLocaleString()} questions are ready for tests</h2>
      <p>
        The question bank holds {total.toLocaleString()} questions. They are checked in batches, and
        only checked questions are used in tests.
      </p>
      <h3>What do you want to do?</h3>
      <ol className="steps">
        {steps.map(([title, to, text, number]) => (
          <li key={title}>
            <Link to={to} className="card step">
              <strong>{title}</strong>
              <span>{text}</span>
              <span className="muted">{number}</span>
            </Link>
          </li>
        ))}
      </ol>
      <h3>The question bank in numbers</h3>
      <div className="cards">
        {cards.map(([label, value, to]) => (
          <Link key={label} to={to} className="card stat">
            <strong>{value.toLocaleString()}</strong>
            <span>{label}</span>
          </Link>
        ))}
      </div>
      {data.open_jobs > 0 && (
        <p className="muted">{data.open_jobs} background jobs waiting or running.</p>
      )}
    </>
  )
}
