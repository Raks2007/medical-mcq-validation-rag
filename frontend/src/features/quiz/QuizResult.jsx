import { OptionList } from '../../components/OptionList.jsx'

const verdict = (r) => {
  if (r.is_correct) return 'Correct'
  return r.chosen ? `Wrong. You chose ${r.chosen}.` : 'Not answered'
}

export function QuizResult({ result, onAgain }) {
  return (
    <>
      <section className="card">
        <h2>Your result</h2>
        <p className="score">{result.score} of {result.total} correct</p>
        {result.withdrawn > 0 && (
          <p className="notice">
            Not counted: {result.withdrawn}. These questions were changed or withdrawn during your test.
          </p>
        )}
        <button type="button" onClick={onAgain}>Take another test</button>
      </section>
      {result.results.map((r, i) => (
        <section key={r.question_id} className="card">
          <p className={r.is_correct ? 'verdict-right' : 'verdict-wrong'}>{verdict(r)}</p>
          <h3>{i + 1}. {r.question_text}</h3>
          <OptionList
            options={Object.entries(r.options).sort().map(([label, text]) => ({ label, text }))}
            marked={[r.correct_option]}
            note="expected answer"
          />
          {r.explanation && (
            <>
              <h3>Explanation</h3>
              <p className="prose">{r.explanation}</p>
            </>
          )}
          {!r.is_human_verified && (
            <p className="muted">
              No person has verified this answer. It comes from the dataset, and an AI chose the same one.
            </p>
          )}
        </section>
      ))}
    </>
  )
}
