import { useState } from 'react'

const KEY = 'mcq.reviewer'

/** The self-declared reviewer name, remembered in this browser. */
export function useReviewer() {
  const [name, setName] = useState(() => localStorage.getItem(KEY) ?? '')
  const update = (value) => {
    setName(value)
    localStorage.setItem(KEY, value)
  }
  return [name, update]
}
