import { useEffect } from 'react'
import { NavLink, Outlet, useLocation } from 'react-router-dom'
import { useApi } from '../hooks/useApi.js'
import { useCan, useSession } from '../hooks/useSession.js'
import { getOverview } from '../services/api.js'
import { setSession } from '../services/session.js'

function Navigation() {
  const { pathname } = useLocation()
  // Refreshed on every page change, so the number follows the reviewer's work.
  const { data, reload } = useApi(getOverview, 'overview')
  useEffect(() => {
    reload()
  }, [pathname, reload])
  const open = data?.open_corrections ?? 0
  return (
    <nav aria-label="Main">
      <NavLink to="/" end>Home</NavLink>
      <NavLink to="/questions">Question bank</NavLink>
      <NavLink to="/review" aria-label={open > 0 ? `Review, ${open} waiting` : 'Review'}>
        Review {open > 0 && <span className="count">{open}</span>}
      </NavLink>
      <NavLink to="/generate">Generate</NavLink>
      <NavLink to="/test">Test</NavLink>
    </nav>
  )
}

export function Layout() {
  const session = useSession()
  const canRead = useCan('read') // users only take tests
  const { pathname } = useLocation()
  useEffect(() => {
    window.scrollTo(0, 0) // no return: some browsers return a promise, which React rejects
  }, [pathname])
  return (
    <div className="app">
      <header>
        <div>
          <h1>Medical MCQ Platform</h1>
          {canRead && <p>Validation &amp; RAG Generation System</p>}
        </div>
        {canRead && <Navigation />}
        <div className="account">
          <span>{session?.name} ({session?.role})</span>
          <button type="button" className="secondary" onClick={() => setSession(null)}>Sign out</button>
        </div>
      </header>
      <main>
        <Outlet />
      </main>
      <footer>
        {canRead ? (
          <>
            AI output is a suggestion. “AI-checked” means an AI chose the same answer without seeing it.
            Only “Human verified” and “Corrected by human” questions were approved by a reviewer.
          </>
        ) : (
          'For practice only, not medical advice. Answers can contain mistakes.'
        )}
      </footer>
    </div>
  )
}
