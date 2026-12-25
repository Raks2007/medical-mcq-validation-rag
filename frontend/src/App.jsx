import { BrowserRouter, Route, Routes } from 'react-router-dom'
import './App.css'
import { Layout } from './components/Layout.jsx'
import { GenerationPage } from './features/generation/GenerationPage.jsx'
import { HomePage } from './features/home/HomePage.jsx'
import { QuestionPage } from './features/questions/QuestionPage.jsx'
import { QuestionsPage } from './features/questions/QuestionsPage.jsx'
import { ReviewPage } from './features/review/ReviewPage.jsx'

export default function App() {
  return (
    <BrowserRouter>
      <Routes>
        <Route element={<Layout />}>
          <Route index element={<HomePage />} />
          <Route path="questions" element={<QuestionsPage />} />
          <Route path="questions/:questionId" element={<QuestionPage />} />
          <Route path="review" element={<ReviewPage />} />
          <Route path="generate" element={<GenerationPage />} />
          <Route path="*" element={<h2>Page not found</h2>} />
        </Route>
      </Routes>
    </BrowserRouter>
  )
}
