import { useState } from 'react'
import { ReviewerField } from '../../components/ReviewerField.jsx'
import { ErrorMessage } from '../../components/Status.jsx'
import { useAction } from '../../hooks/useApi.js'
import { useReviewer } from '../../hooks/useReviewer.js'
import { reviewQuestion } from '../../services/api.js'

export function ReviewPanel({ question, hasOpen, onDone }) {
  const [reviewer, setReviewer] = useReviewer()
  const [note, setNote] = useState('')
  const review = useAction(reviewQuestion)
  const ready = reviewer.trim() !== '' && !review.busy

  const submit = async (decision) => {
    const result = await review.run(question.question_id, {
      decision,
      reviewer,
      note: note || null,
      content_version: question.content_version,
    })
    if (result) {
      setNote('')
      onDone()
    }
  }

  return (
    <section className="card">
      <h3>Human review</h3>
      <p className="muted">
        Verify only if you have checked the marked answer and the explanation yourself. Verified
        questions become sources for generation.
      </p>
      <ReviewerField value={reviewer} onChange={setReviewer} />
      <label className="field">
        Note (optional)
        <textarea rows={2} value={note} onChange={(e) => setNote(e.target.value)} maxLength={2000} />
      </label>
      {hasOpen && <p className="muted">Decide the open suggestions above before verifying.</p>}
      <ErrorMessage error={review.error} />
      <div className="actions">
        <button type="button" disabled={!ready || hasOpen} onClick={() => submit('verify')}>
          Verify question
        </button>
        <button type="button" className="secondary" disabled={!ready} onClick={() => submit('flag')}>
          Flag
        </button>
        <button type="button" className="secondary" disabled={!ready} onClick={() => submit('reject')}>
          Reject question
        </button>
      </div>
    </section>
  )
}
