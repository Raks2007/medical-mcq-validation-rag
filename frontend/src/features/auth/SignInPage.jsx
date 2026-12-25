import { useState } from 'react'
import { ErrorMessage } from '../../components/Status.jsx'
import { useAction } from '../../hooks/useApi.js'
import { signIn } from '../../services/api.js'
import { setSession } from '../../services/session.js'

export function SignInPage() {
  const [name, setName] = useState('')
  const [password, setPassword] = useState('')
  const action = useAction(signIn)

  const submit = async (e) => {
    e.preventDefault()
    const session = await action.run({ name, password })
    if (session) setSession(session)
  }

  return (
    <div className="app">
      <main className="sign-in">
        <form className="card" onSubmit={submit}>
          <h1>Medical MCQ Platform</h1>
          <label className="field">
            Name
            <input value={name} onChange={(e) => setName(e.target.value)} autoComplete="username" autoFocus required />
          </label>
          <label className="field">
            Password
            <input
              type="password"
              value={password}
              onChange={(e) => setPassword(e.target.value)}
              autoComplete="current-password"
              required
            />
          </label>
          <ErrorMessage error={action.error} />
          <button type="submit" disabled={action.busy}>Sign in</button>
          <p className="muted">An administrator creates accounts.</p>
        </form>
      </main>
    </div>
  )
}
