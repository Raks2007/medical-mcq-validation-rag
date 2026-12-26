import { Link, useLocation, useParams } from 'react-router-dom'
import { OptionList } from '../../components/OptionList.jsx'
import { ErrorMessage, Loading, SourceLabel, StatusBadge } from '../../components/Status.jsx'
import { useApi } from '../../hooks/useApi.js'
import { useCan } from '../../hooks/useSession.js'
import { getQuestion, getQuestionCorrections, getValidation } from '../../services/api.js'
import { CorrectionCard } from '../review/CorrectionCard.jsx'
import { ProposeCorrection } from '../review/ProposeCorrection.jsx'
import { ReviewPanel } from '../review/ReviewPanel.jsx'
import { ValidationPanel } from './ValidationPanel.jsx'

const load = (id) => async () => {
  const [question, validation, corrections] = await Promise.all([
    getQuestion(id),
    getValidation(id),
    getQuestionCorrections(id),
  ])
  return { question, validation, corrections: corrections.items }
}

export function QuestionPage() {
  const { questionId } = useParams()
  // The list the person came from, with its filters.
  const back = useLocation().state?.back ?? { to: '/questions', label: 'Question bank' }
  const canReview = useCan('review')
  const { data, error, loading, reload } = useApi(load(questionId), questionId)
  if (loading) return <Loading />
  if (error) return <ErrorMessage error={error} />

  const { question, validation, corrections } = data
  const open = corrections.filter((c) => c.status === 'pending' || c.status === 'approved')
  // Remount the forms when the content changes, so they never hold old text.
  const formKey = `${question.question_id}-${question.content_version}`

  return (
    <>
      <p className="muted">
        <Link to={back.to}>← Back to {back.label}</Link> · Question #{question.question_id}
      </p>
      <section className="card">
        <div className="meta">
          <StatusBadge status={question.status} aiChecked={question.is_ai_checked} />
          {question.source_type === 'generated' && <span className="badge">AI-generated</span>}
          <span>
            {question.subject_name}
            {question.topic_name && ` · ${question.topic_name}`}
          </span>
          <span>version {question.content_version}</span>
        </div>
        <h2>{question.question_text}</h2>
        <OptionList
          options={question.options.map((o) => ({ label: o.option_label, text: o.option_text }))}
          marked={question.options.filter((o) => o.is_correct).map((o) => o.option_label)}
        />
        <h3>Explanation</h3>
        <p className="prose">{question.explanation || 'No explanation in the source data.'}</p>
        {!question.is_human_verified && (
          <p className="notice notice-warning">
            {question.is_ai_checked &&
              'An AI chose the same answer without seeing it. That can still be wrong. '}
            The marked answer has not been verified by a human reviewer.
          </p>
        )}
      </section>

      {question.sources.length > 0 && (
        <section className="card">
          <h3>Generated from these questions</h3>
          <ol>
            {question.sources.map((s) => (
              <li key={s.question_id}>
                <Link to={`/questions/${s.question_id}`}>{s.question_text}</Link>
                <SourceLabel verified={s.is_human_verified} />
              </li>
            ))}
          </ol>
        </section>
      )}

      {corrections.length > 0 && (
        <section>
          <h3>Correction suggestions</h3>
          {corrections.map((c) => (
            <CorrectionCard
              key={c.correction_id}
              correction={c}
              question={question.content_version === c.base_content_version ? question : null}
              onChange={reload}
            />
          ))}
        </section>
      )}

      {canReview && (
        <>
          <ReviewPanel key={`r${formKey}`} question={question} hasOpen={open.length > 0} onDone={reload} />
          <ProposeCorrection key={`p${formKey}`} question={question} onDone={reload} />
        </>
      )}

      <ValidationPanel questionId={question.question_id} validation={validation} onDone={reload} />

      {question.revisions.length > 0 && (
        <section className="card">
          <h3>Previous versions</h3>
          {question.revisions.map((r) => (
            <details key={r.revision_id}>
              <summary>
                Version {r.previous_content_version}, replaced by {r.changed_by} on{' '}
                {new Date(r.created_at).toLocaleString()}
              </summary>
              <p className="prose">{r.previous_question_text}</p>
              <OptionList
                options={r.previous_options}
                marked={r.previous_options.filter((o) => o.is_correct).map((o) => o.label)}
              />
            </details>
          ))}
        </section>
      )}
    </>
  )
}
