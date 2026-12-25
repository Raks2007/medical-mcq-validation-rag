export function Pager({ offset, limit, total, onChange }) {
  if (total <= limit) return null
  return (
    <div className="pager">
      <button type="button" disabled={offset === 0} onClick={() => onChange(offset - limit)}>
        Previous
      </button>
      <span>
        {offset + 1}–{Math.min(offset + limit, total)} of {total}
      </span>
      <button type="button" disabled={offset + limit >= total} onClick={() => onChange(offset + limit)}>
        Next
      </button>
    </div>
  )
}
