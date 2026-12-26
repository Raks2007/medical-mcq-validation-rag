import { useEffect, useState } from 'react'
import { getGeneration } from '../../services/api.js'

const POLL_MS = 2000

/** Follow one generation request until it ends. Null without a request. */
export function useGeneration(id) {
  const [state, setState] = useState(null)

  useEffect(() => {
    if (!id) return undefined
    let timer
    let stopped = false
    const poll = async () => {
      let next = null
      try {
        next = await getGeneration(id)
      } catch (error) {
        // A short interruption of the connection does not stop the worker.
        if (error.status > 0 && error.status < 500) next = { status: 'failed', error: error.message }
      }
      if (stopped) return
      if (next) setState({ ...next, id })
      if (!next || next.status === 'queued' || next.status === 'running') {
        timer = setTimeout(poll, POLL_MS)
      }
    }
    poll()
    return () => {
      stopped = true
      clearTimeout(timer)
    }
  }, [id])

  if (!id) return null
  return state?.id === id ? state : { status: 'queued', error: null, result: null }
}
