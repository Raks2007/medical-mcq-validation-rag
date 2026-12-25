import { useCallback, useEffect, useState } from 'react'

/** Load data when `key` changes. Responses to an outdated key are ignored. */
export function useApi(load, key) {
  const [state, setState] = useState({ key: undefined, data: null, error: null })
  const [version, setVersion] = useState(0)

  useEffect(() => {
    let current = true
    load().then(
      (data) => current && setState({ key, data, error: null }),
      (error) => current && setState({ key, data: null, error }),
    )
    return () => {
      current = false
    }
    // `load` is a new function every render; `key` stands for its inputs.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key, version])

  const reload = useCallback(() => setVersion((v) => v + 1), [])
  const stale = state.key !== key
  return {
    data: stale ? null : state.data,
    error: stale ? null : state.error,
    loading: stale,
    reload,
  }
}

/** Run an action once at a time and keep its error. Resolves to undefined on failure. */
export function useAction(action) {
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState(null)
  const run = async (...args) => {
    setBusy(true)
    setError(null)
    try {
      return await action(...args)
    } catch (caught) {
      setError(caught)
      return undefined
    } finally {
      setBusy(false)
    }
  }
  return { run, busy, error }
}
