import { NavLink, Outlet } from 'react-router-dom'
import { useSession } from '../hooks/useSession.js'
import { setSession } from '../services/session.js'

export function Layout() {
  const session = useSession()
  return (
    <div className="app">
      <header>
        <div>
          <h1>Medical MCQ Platform</h1>
          <p>Validation &amp; RAG Generation System</p>
        </div>
        <nav>
          <NavLink to="/" end>Home</NavLink>
          <NavLink to="/questions">Questions</NavLink>
          <NavLink to="/review">Review</NavLink>
          <NavLink to="/generate">Generate</NavLink>
        </nav>
        <div className="account">
          <span>{session?.name} ({session?.role})</span>
          <button type="button" className="secondary" onClick={() => setSession(null)}>Sign out</button>
        </div>
      </header>
      <main>
        <Outlet />
      </main>
      <footer>
        AI output is a suggestion. Only questions marked “Human verified” or “Corrected by human”
        have been approved by a reviewer.
      </footer>
    </div>
  )
}
