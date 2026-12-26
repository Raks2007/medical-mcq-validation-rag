import { BrowserRouter, Route, Routes } from 'react-router-dom'
import './App.css'
import { Layout } from './components/Layout.jsx'
import { SignInPage } from './features/auth/SignInPage.jsx'
import { GenerationPage } from './features/generation/GenerationPage.jsx'
import { HomePage } from './features/home/HomePage.jsx'
import { QuestionPage } from './features/questions/QuestionPage.jsx'
import { QuestionsPage } from './features/questions/QuestionsPage.jsx'
import { QuizPage } from './features/quiz/QuizPage.jsx'
import { ReviewPage } from './features/review/ReviewPage.jsx'
import { useCan, useSession } from './hooks/useSession.js'

export default function App() {
  const session = useSession()
  const canRead = useCan('read')
  if (!session) return <SignInPage />
  return (
    <BrowserRouter>
      <Routes>
        <Route element={<Layout />}>
          <Route index element={canRead ? <HomePage /> : <QuizPage />} />
          {canRead && (
            <>
              <Route path="questions" element={<QuestionsPage />} />
              <Route path="questions/:questionId" element={<QuestionPage />} />
              <Route path="review" element={<ReviewPage />} />
              <Route path="generate" element={<GenerationPage />} />
              <Route path="test" element={<QuizPage />} />
            </>
          )}
          <Route path="*" element={<h2>Page not found</h2>} />
        </Route>
      </Routes>
    </BrowserRouter>
  )
}
