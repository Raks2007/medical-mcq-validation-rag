// The signed-in account. Kept in sessionStorage: it ends when the tab closes.
const KEY = 'mcq.session'
const listeners = new Set()

function read() {
  try {
    const saved = JSON.parse(sessionStorage.getItem(KEY))
    return saved && saved.expires_at * 1000 > Date.now() ? saved : null
  } catch {
    return null
  }
}

let session = read()

export const getSession = () => session

export function setSession(value) {
  session = value
  if (value) sessionStorage.setItem(KEY, JSON.stringify(value))
  else sessionStorage.removeItem(KEY)
  listeners.forEach((listener) => listener())
}

export function subscribe(listener) {
  listeners.add(listener)
  return () => listeners.delete(listener)
}
