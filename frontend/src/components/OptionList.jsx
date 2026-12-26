/** `marked`: labels of the stored correct answer(s). */
export function OptionList({ options, marked, note = 'marked answer' }) {
  return (
    <ul className="options">
      {options.map(({ label, text }) => {
        const isMarked = marked.includes(label)
        return (
          <li key={label} className={isMarked ? 'option option-marked' : 'option'}>
            <strong>{label}</strong> <span>{text}</span>
            {isMarked && <em>{note}</em>}
          </li>
        )
      })}
    </ul>
  )
}
