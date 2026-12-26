import { useState } from 'react'
import { ErrorMessage } from '../../components/Status.jsx'
import { useAction } from '../../hooks/useApi.js'
import { markQuiz, startQuiz } from '../../services/api.js'
import { QuizResult } from './QuizResult.jsx'

const LENGTHS = [5, 10, 20, 50]

/** Choose a length, answer the questions one by one, then see the result. */
export function QuizPage() {
  const [count, setCount] = useState(10)
  const [questions, setQuestions] = useState(null)
  const [chosen, setChosen] = useState({}) // question_id -> label
  const [index, setIndex] = useState(0)
  const [result, setResult] = useState(null)
  const start = useAction(startQuiz)
  const mark = useAction(markQuiz)

  const begin = async (e) => {
    e.preventDefault()
    const quiz = await start.run({ count })
    if (!quiz) return
    setChosen({})
    setIndex(0)
    setQuestions(quiz.questions)
  }

  const submit = async () => {
    const marked = await mark.run({
      answers: questions.map((q) => ({
        question_id: q.question_id,
        content_version: q.content_version,
        chosen: chosen[q.question_id] ?? null,
      })),
    })
    if (!marked) return
    setResult(marked)
    setQuestions(null)
  }

  if (result) return <QuizResult result={result} onAgain={() => setResult(null)} />

  if (!questions) {
    return (
      <form className="card" onSubmit={begin}>
        <h2>Take a test</h2>
        <p>You see your score, the answers and the explanations after you submit.</p>
        <label className="field">
          Number of questions
          <select value={count} onChange={(e) => setCount(Number(e.target.value))}>
            {LENGTHS.map((n) => <option key={n}>{n}</option>)}
          </select>
        </label>
        <ErrorMessage error={start.error} />
        <button type="submit" disabled={start.busy}>Start test</button>
      </form>
    )
  }

  const question = questions[index]
  const unanswered = questions.filter((q) => !chosen[q.question_id]).length
  const last = index === questions.length - 1
  return (
    <section className="card">
      <p className="muted">
        Question {index + 1} of {questions.length} · {questions.length - unanswered} answered
      </p>
      <progress value={questions.length - unanswered} max={questions.length} aria-label="Answered" />
      <div className="quiz-numbers">
        {questions.map((q, i) => (
          <button
            key={q.question_id}
            type="button"
            className={chosen[q.question_id] ? '' : 'secondary'}
            aria-label={`Question ${i + 1}, ${chosen[q.question_id] ? 'answered' : 'not answered'}`}
            aria-current={i === index ? 'step' : undefined}
            disabled={mark.busy}
            onClick={() => setIndex(i)}
          >
            {i + 1}
          </button>
        ))}
      </div>
      <fieldset className="quiz-options" key={question.question_id} disabled={mark.busy}>
        <legend>{question.question_text}</legend>
        {Object.entries(question.options).sort().map(([label, text]) => (
          <label key={label} className={chosen[question.question_id] === label ? 'option option-marked' : 'option'}>
            <input
              type="radio"
              name={`question-${question.question_id}`}
              checked={chosen[question.question_id] === label}
              onChange={() => setChosen({ ...chosen, [question.question_id]: label })}
            />
            <strong>{label}</strong> <span>{text}</span>
          </label>
        ))}
      </fieldset>
      {last && unanswered > 0 && (
        <p className="notice notice-warning">
          Not answered: {unanswered}. Unanswered questions count as wrong.
        </p>
      )}
      <ErrorMessage error={mark.error} />
      <div className="actions">
        <button type="button" className="secondary" disabled={index === 0 || mark.busy} onClick={() => setIndex(index - 1)}>
          Previous
        </button>
        {last ? (
          <button type="button" disabled={mark.busy} onClick={submit}>Submit test</button>
        ) : (
          <button type="button" onClick={() => setIndex(index + 1)}>Next</button>
        )}
      </div>
    </section>
  )
}
