import { Link, useSearchParams } from 'react-router-dom'
import { Pager } from '../../components/Pager.jsx'
import { ErrorMessage, Loading } from '../../components/Status.jsx'
import { useApi } from '../../hooks/useApi.js'
import { listCorrections } from '../../services/api.js'
import { CorrectionCard } from './CorrectionCard.jsx'

const LIMIT = 10

export function ReviewPage() {
  // In the address, so that going back to this page keeps the filters.
  const [params, setParams] = useSearchParams()
  const filter = {
    status: params.get('status') ?? 'pending',
    proposed_by: params.get('proposed_by') ?? '',
    offset: Number(params.get('offset')) || 0,
  }
  const setFilter = (changes) => setParams({ ...filter, ...changes })
  const back = { to: `/review?${params}`, label: 'Review' }
  const { data, error, loading, reload } = useApi(
    () => listCorrections({ ...filter, limit: LIMIT }),
    JSON.stringify(filter),
  )
  return (
    <>
      <h2>Review suggestions</h2>
      <p className="muted">
        Click a question to compare the suggestion with all its options. The AI is often wrong, so
        check before approving.
      </p>
      <p>
        <Link to="/questions?source_type=generated&status=pending_validation">
          AI-generated questions waiting for a person
        </Link>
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
        <label className="field">
          Suggested by
          <select
            value={filter.proposed_by}
            onChange={(e) => setFilter({ proposed_by: e.target.value, offset: 0 })}
          >
            <option value="">Anyone</option>
            <option value="human">A person</option>
            <option value="ai">The AI</option>
          </select>
        </label>
      </div>
      <ErrorMessage error={error} />
      {loading && <Loading />}
      {data?.total === 0 && <p className="muted">No suggestions match these filters.</p>}
      {data?.items.map((c) => (
        <CorrectionCard key={c.correction_id} correction={c} question={null} back={back} onChange={reload} />
      ))}
      {data && (
        <Pager
          offset={filter.offset}
          limit={LIMIT}
          total={data.total}
          onChange={(offset) => setFilter({ offset })}
        />
      )}
    </>
  )
}
