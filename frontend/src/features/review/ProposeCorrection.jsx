import { useState } from 'react'
import { ReviewerField } from '../../components/ReviewerField.jsx'
import { ErrorMessage } from '../../components/Status.jsx'
import { useAction } from '../../hooks/useApi.js'
import { useReviewer } from '../../hooks/useReviewer.js'
import { proposeCorrection } from '../../services/api.js'

export function ProposeCorrection({ question, onDone }) {
  const marked = question.options.filter((o) => o.is_correct).map((o) => o.option_label)
  const original = Object.fromEntries(question.options.map((o) => [o.option_label, o.option_text]))
  const [reviewer, setReviewer] = useReviewer()
  const [text, setText] = useState(question.question_text)
  const [explanation, setExplanation] = useState(question.explanation ?? '')
  const [options, setOptions] = useState(original)
  const [correct, setCorrect] = useState(marked[0])
  const [note, setNote] = useState('')
  const propose = useAction(proposeCorrection)

  const changes = {}
  if (text.trim() !== question.question_text) changes.question_text = text
  if (explanation.trim() && explanation.trim() !== question.explanation) {
    changes.explanation = explanation
  }
  if (!(marked.length === 1 && marked[0] === correct)) changes.correct_option = correct
  const edited = Object.entries(options).filter(([label, value]) => value.trim() !== original[label])
  if (edited.length) changes.options = Object.fromEntries(edited)
  const changed = Object.keys(changes).length > 0

  const submit = async (e) => {
    e.preventDefault()
    const result = await propose.run(question.question_id, {
      ...changes,
      reviewer,
      note: note || null,
      content_version: question.content_version,
    })
    if (result) onDone()
  }

  return (
    <details className="card">
      <summary>Propose a correction</summary>
      <form onSubmit={submit}>
        <p className="muted">
          This creates a suggestion. The question changes only after it is approved and applied.
        </p>
        <label className="field">
          Question
          <textarea rows={3} value={text} onChange={(e) => setText(e.target.value)} required />
        </label>
        {Object.keys(options).map((label) => (
          <div key={label} className="option-edit">
            <label>
              <input
                type="radio"
                name="correct"
                checked={correct === label}
                onChange={() => setCorrect(label)}
                aria-label={`Option ${label} is correct`}
              />
              {label}
            </label>
            <input
              value={options[label]}
              onChange={(e) => setOptions({ ...options, [label]: e.target.value })}
              aria-label={`Option ${label} text`}
              maxLength={1000}
              required
            />
          </div>
        ))}
        <label className="field">
          Explanation
          <textarea rows={4} value={explanation} onChange={(e) => setExplanation(e.target.value)} />
        </label>
        <label className="field">
          Reason for the change
          <input value={note} onChange={(e) => setNote(e.target.value)} maxLength={2000} />
        </label>
        <ReviewerField value={reviewer} onChange={setReviewer} />
        <ErrorMessage error={propose.error} />
        <button type="submit" disabled={!changed || !reviewer.trim() || propose.busy}>
          Submit suggestion
        </button>
      </form>
    </details>
  )
}
