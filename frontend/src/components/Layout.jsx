import { NavLink, Outlet } from 'react-router-dom'
import { useCan, useSession } from '../hooks/useSession.js'
import { setSession } from '../services/session.js'

export function Layout() {
  const session = useSession()
  const canRead = useCan('read') // users only take tests
  return (
    <div className="app">
      <header>
        <div>
          <h1>Medical MCQ Platform</h1>
          {canRead && <p>Validation &amp; RAG Generation System</p>}
        </div>
        {canRead && (
          <nav>
            <NavLink to="/" end>Home</NavLink>
            <NavLink to="/questions">Questions</NavLink>
            <NavLink to="/review">Review</NavLink>
            <NavLink to="/generate">Generate</NavLink>
            <NavLink to="/test">Test</NavLink>
          </nav>
        )}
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
