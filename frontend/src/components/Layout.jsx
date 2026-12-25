import { NavLink, Outlet } from 'react-router-dom'

export function Layout() {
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
