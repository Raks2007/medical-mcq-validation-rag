const LABELS = {
  pending_validation: 'Not reviewed',
  validated: 'Human verified',
  corrected: 'Corrected by human',
  flagged: 'Flagged',
  rejected: 'Rejected',
  archived: 'Archived',
}

export function StatusBadge({ status, aiChecked }) {
  if (aiChecked) return <span className="badge badge-ai">AI-checked</span>
  return <span className={`badge badge-${status}`}>{LABELS[status] ?? status}</span>
}

export const SourceLabel = ({ verified }) => (
  <span className="muted"> ({verified ? 'human verified' : 'AI-checked'})</span>
)

export function ErrorMessage({ error }) {
  if (!error) return null
  return (
    <div className="notice notice-error" role="alert">
      {error.message}
      {error.details?.length > 0 && (
        <ul>
          {error.details.map((d) => (
            <li key={`${d.field}${d.message}`}>
              {d.field}: {d.message}
            </li>
          ))}
        </ul>
      )}
    </div>
  )
}

export const Loading = () => <p className="muted" role="status">Loading…</p>
