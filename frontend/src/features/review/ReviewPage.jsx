import { useState } from 'react'
import { Pager } from '../../components/Pager.jsx'
import { ErrorMessage, Loading } from '../../components/Status.jsx'
import { useApi } from '../../hooks/useApi.js'
import { listCorrections } from '../../services/api.js'
import { CorrectionCard } from './CorrectionCard.jsx'

const LIMIT = 10

export function ReviewPage() {
  const [filter, setFilter] = useState({ status: 'pending', proposed_by: '', offset: 0 })
  const { data, error, loading, reload } = useApi(
    () => listCorrections({ ...filter, limit: LIMIT }),
    JSON.stringify(filter),
  )
  return (
    <>
      <h2>Correction suggestions</h2>
      <p className="muted">
        Open a question to compare a suggestion with its current content, or to review questions
        that have no suggestion. The AI is often wrong, so check its suggestions before approving.
      </p>
      <div className="filters">
        <label className="field">
          Status
          <select
            value={filter.status}
            onChange={(e) => setFilter({ ...filter, status: e.target.value, offset: 0 })}
          >
            <option value="pending">Awaiting decision</option>
            <option value="approved">Approved, not applied</option>
            <option value="applied">Applied</option>
            <option value="rejected">Rejected</option>
            <option value="superseded">Outdated</option>
          </select>
        </label>
        <label className="field">
          Suggested by
          <select
            value={filter.proposed_by}
            onChange={(e) => setFilter({ ...filter, proposed_by: e.target.value, offset: 0 })}
          >
            <option value="">Anyone</option>
            <option value="human">A person</option>
            <option value="ai">The AI</option>
          </select>
        </label>
      </div>
      <ErrorMessage error={error} />
      {loading && <Loading />}
      {data?.total === 0 && <p className="muted">Nothing here.</p>}
      {data?.items.map((c) => (
        <CorrectionCard key={c.correction_id} correction={c} question={null} showQuestion onChange={reload} />
      ))}
      {data && (
        <Pager
          offset={filter.offset}
          limit={LIMIT}
          total={data.total}
          onChange={(offset) => setFilter({ ...filter, offset })}
        />
      )}
    </>
  )
}
