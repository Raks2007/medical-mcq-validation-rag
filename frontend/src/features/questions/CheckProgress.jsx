import { useEffect, useRef, useState } from 'react'
import { ErrorMessage } from '../../components/Status.jsx'
import { useAction } from '../../hooks/useApi.js'
import { cancelValidation, getOverview } from '../../services/api.js'

const POLL_MS = 5000

/** How many AI checks are left. Change `refresh` to look again at once. */
export function CheckProgress({ refresh, onProgress }) {
  const [left, setLeft] = useState(0)
  const [version, setVersion] = useState(0)
  const [error, setError] = useState(null)
  const previous = useRef(0)
  const stop = useAction(cancelValidation)

  useEffect(() => {
    let timer
    let current = true
    const look = async () => {
      let open = previous.current
      try {
        open = (await getOverview()).open_checks
        if (!current) return
        setError(null)
        setLeft(open)
        if (open < previous.current) onProgress()
        previous.current = open
      } catch (caught) {
        if (!current) return
        setError(caught)
      }
      if (open > 0) timer = setTimeout(look, POLL_MS)
    }
    look()
    return () => {
      current = false
      clearTimeout(timer)
    }
  }, [refresh, version, onProgress])

  if (left === 0 && !stop.error) return null
  return (
    <>
      <ErrorMessage error={stop.error ?? error} />
      {left > 0 && (
        <div className="notice title-row" role="status">
          <span>
            AI checks left: {left}. About {Math.max(1, Math.round((left * 25) / 60))} min. You can
            keep using the app.
          </span>
          <button
            type="button"
            className="secondary"
            disabled={stop.busy}
            onClick={async () => {
              if (await stop.run()) setVersion((v) => v + 1)
            }}
          >
            Stop checking
          </button>
        </div>
      )}
    </>
  )
}
