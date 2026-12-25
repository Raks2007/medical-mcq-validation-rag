/** What a correction would change, next to the current value when known. */
export function ProposedChanges({ changes, question }) {
  const current = (label) => question?.options.find((o) => o.option_label === label)?.option_text
  const marked = question?.options.filter((o) => o.is_correct).map((o) => o.option_label)
  const rows = []
  if (changes.question_text) rows.push(['Question', question?.question_text, changes.question_text])
  if (changes.correct_option) rows.push(['Correct option', marked?.join(', '), changes.correct_option])
  for (const [label, text] of Object.entries(changes.options ?? {})) {
    rows.push([`Option ${label}`, current(label), text])
  }
  if ('explanation' in changes) {
    rows.push(['Explanation', question?.explanation, changes.explanation ?? '(removed)'])
  }
  return (
    <dl className="changes">
      {rows.map(([name, before, after]) => (
        <div key={name}>
          <dt>{name}</dt>
          {question && <dd className="before">{before || '(empty)'}</dd>}
          <dd className="after">{after}</dd>
        </div>
      ))}
    </dl>
  )
}
