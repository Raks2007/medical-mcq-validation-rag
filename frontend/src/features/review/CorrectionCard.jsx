import { useState } from 'react'
import { Link } from 'react-router-dom'
import { ProposedChanges } from '../../components/ProposedChanges.jsx'
import { ReviewerField } from '../../components/ReviewerField.jsx'
import { ErrorMessage } from '../../components/Status.jsx'
import { useAction } from '../../hooks/useApi.js'
import { useReviewer } from '../../hooks/useReviewer.js'
import { applyCorrection, decideCorrection } from '../../services/api.js'

const STATUS = {
  pending: 'Suggestion, awaiting decision',
  approved: 'Approved, not applied yet',
  rejected: 'Rejected',
  applied: 'Applied',
  superseded: 'Outdated',
}

/** `question` is the current content, to compare with; null when unknown. */
export function CorrectionCard({ correction: c, question, showQuestion, onChange }) {
  const [reviewer, setReviewer] = useReviewer()
  const [note, setNote] = useState('')
  const [confirming, setConfirming] = useState(false)
  const decide = useAction(decideCorrection)
  const apply = useAction(applyCorrection)
  const busy = decide.busy || apply.busy
  const ready = reviewer.trim() !== '' && !busy
  const human = c.validation_details.validator_type === 'human'

  const onDecide = async (decision) => {
    if (await decide.run(c.correction_id, { decision, reviewer, note: note || null })) onChange()
  }
  const onApply = async () => {
    if (await apply.run(c.correction_id, { reviewer })) onChange()
    setConfirming(false)
  }

  return (
    <article className="card">
      <div className="meta">
        <span className={`badge badge-${c.status}`}>{STATUS[c.status]}</span>
        <span>
          {human ? `Proposed by ${c.validation_details.reviewer}` : `AI suggestion (${c.model_name})`}
        </span>
      </div>
      {showQuestion && <Link to={`/questions/${c.question_id}`}>{c.question_text}</Link>}
      <ProposedChanges changes={c.proposed_changes} question={question} />
      {c.validation_details.message && (
        <p className="prose"><strong>Reason:</strong> {c.validation_details.message}</p>
      )}
      {c.decided_by && c.status !== 'superseded' && (
        <p className="muted">
          Decided by {c.decided_by}{c.decision_note && `: ${c.decision_note}`}
        </p>
      )}
      {c.superseded_reason && <p className="muted">{c.superseded_reason}</p>}

      <ErrorMessage error={decide.error ?? apply.error} />
      {(c.status === 'pending' || c.status === 'approved') && (
        <ReviewerField value={reviewer} onChange={setReviewer} />
      )}
      {c.status === 'pending' && (
        <>
          <label className="field">
            Note (optional)
            <input value={note} onChange={(e) => setNote(e.target.value)} maxLength={2000} />
          </label>
          <div className="actions">
            <button type="button" disabled={!ready} onClick={() => onDecide('approved')}>
              Approve suggestion
            </button>
            <button type="button" className="secondary" disabled={!ready} onClick={() => onDecide('rejected')}>
              Reject suggestion
            </button>
          </div>
        </>
      )}
      {c.status === 'approved' && !confirming && (
        <button type="button" disabled={!ready} onClick={() => setConfirming(true)}>
          Apply to question
        </button>
      )}
      {c.status === 'approved' && confirming && (
        <div className="notice notice-warning">
          <p>This changes the stored question. The current version is kept in its history.</p>
          <div className="actions">
            <button type="button" disabled={!ready} onClick={onApply}>Change the question</button>
            <button type="button" className="secondary" onClick={() => setConfirming(false)}>
              Cancel
            </button>
          </div>
        </div>
      )}
    </article>
  )
}
