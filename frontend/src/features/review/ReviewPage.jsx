import { useState } from 'react'
import { Pager } from '../../components/Pager.jsx'
import { ErrorMessage, Loading } from '../../components/Status.jsx'
import { useApi } from '../../hooks/useApi.js'
import { listCorrections } from '../../services/api.js'
import { CorrectionCard } from './CorrectionCard.jsx'

const LIMIT = 10

export function ReviewPage() {
  const [filter, setFilter] = useState({ status: 'pending', offset: 0 })
  const { data, error, loading, reload } = useApi(
    () => listCorrections({ ...filter, limit: LIMIT }),
    JSON.stringify(filter),
  )
  return (
    <>
      <h2>Correction suggestions</h2>
      <p className="muted">
        Open a question to compare a suggestion with its current content, or to review questions
        that have no suggestion.
      </p>
      <div className="filters">
        <label className="field">
          Status
          <select
            value={filter.status}
            onChange={(e) => setFilter({ status: e.target.value, offset: 0 })}
          >
            <option value="pending">Awaiting decision</option>
            <option value="approved">Approved, not applied</option>
            <option value="applied">Applied</option>
            <option value="rejected">Rejected</option>
            <option value="superseded">Outdated</option>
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
