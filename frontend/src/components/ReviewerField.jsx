export function ReviewerField({ value, onChange }) {
  return (
    <label className="field">
      Your name (recorded with the decision)
      <input value={value} onChange={(e) => onChange(e.target.value)} maxLength={200} />
    </label>
  )
}
