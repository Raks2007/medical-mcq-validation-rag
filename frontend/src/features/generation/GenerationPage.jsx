import { useState } from 'react'
import { Link } from 'react-router-dom'
import { OptionList } from '../../components/OptionList.jsx'
import { ErrorMessage, SourceLabel } from '../../components/Status.jsx'
import { useAction, useApi } from '../../hooks/useApi.js'
import { generateQuestion, listSubjects, listTopics } from '../../services/api.js'

const sourceCount = (item) => item.verified_count + item.ai_checked_count
const noTopics = async () => ({ items: [] })

export function GenerationPage() {
  const [subjectId, setSubjectId] = useState('')
  const [topicId, setTopicId] = useState('')
  const [keyword, setKeyword] = useState('')
  const [result, setResult] = useState(null)
  const subjects = useApi(listSubjects, 'subjects')
  const topics = useApi(subjectId ? () => listTopics(subjectId) : noTopics, `topics-${subjectId}`)
  const generate = useAction(generateQuestion)
  const subject = subjects.data?.items.find((s) => String(s.subject_id) === subjectId)
  const topic = topics.data?.items.find((t) => String(t.topic_id) === topicId)
  const scope = topicId ? topic : subject

  const submit = async (e) => {
    e.preventDefault()
    setResult(null)
    const generated = await generate.run({
      subject_id: Number(subjectId),
      topic_id: topicId ? Number(topicId) : null,
      keyword: keyword.trim() || null,
    })
    if (generated) setResult(generated)
  }

  return (
    <>
      <h2>Generate a question</h2>
      <form className="card" onSubmit={submit}>
        <label className="field">
          Subject
          <select
            value={subjectId}
            onChange={(e) => {
              setSubjectId(e.target.value)
              setTopicId('')
            }}
            required
          >
            <option value="">Select a subject</option>
            {subjects.data?.items.map((s) => (
              <option key={s.subject_id} value={s.subject_id}>
                {s.name} ({sourceCount(s)} sources)
              </option>
            ))}
          </select>
        </label>
        <label className="field">
          Topic
          <select
            value={topicId}
            onChange={(e) => setTopicId(e.target.value)}
            disabled={!subjectId || topics.loading}
          >
            <option value="">
              All topics{subject ? ` (${sourceCount(subject)} sources)` : ''}
            </option>
            {topics.data?.items.map((t) => (
              <option key={t.topic_id} value={t.topic_id}>
                {t.name} ({sourceCount(t)} sources)
              </option>
            ))}
          </select>
        </label>
        <label className="field">
          Keyword (optional)
          <input value={keyword} onChange={(e) => setKeyword(e.target.value)} maxLength={200} />
        </label>
        {scope && sourceCount(scope) > 0 && (
          <p className="muted">
            {scope.verified_count} human verified, {scope.ai_checked_count} AI-checked.
          </p>
        )}
        {scope && sourceCount(scope) === 0 && (
          <p className="notice notice-warning">
            This {topicId ? 'topic' : 'subject'} has no checked questions yet, so there is nothing to generate from.{' '}
            <Link to={`/questions?subject_id=${subjectId}`}>Check questions</Link>
          </p>
        )}
        <ErrorMessage error={subjects.error ?? topics.error ?? generate.error} />
        <button type="submit" disabled={!scope || sourceCount(scope) === 0 || generate.busy}>
          {generate.busy ? 'Generating…' : 'Generate'}
        </button>
      </form>

      {result && (
        <section className="card">
          <p className="notice notice-warning">
            AI-generated and not verified. Do not use it until a human has reviewed it.
          </p>
          {result.keyword_used === false && (
            <p className="notice notice-warning">
              The question does not name your keyword, so it may be about something else.
            </p>
          )}
          {result.keyword_covered === false && (
            <p className="notice notice-warning">
              None of the sources is closely about your keyword, so the AI may have relied on its
              own knowledge. Check the facts with extra care, or AI-check more questions first.
            </p>
          )}
          <h3>{result.question}</h3>
          <OptionList
            options={Object.entries(result.options).map(([label, text]) => ({ label, text }))}
            marked={[result.correct_option]}
          />
          <h3>Explanation</h3>
          <p className="prose">{result.detailed_explanation}</p>
          <h3>Source questions used</h3>
          <ol>
            {result.sources.map((s) => (
              <li key={s.question_id}>
                <Link to={`/questions/${s.question_id}`}>{s.question_text}</Link>
                <SourceLabel verified={s.is_human_verified} />
              </li>
            ))}
          </ol>
          <Link to={`/questions/${result.question_id}`}>Review this question</Link>
        </section>
      )}
    </>
  )
}
