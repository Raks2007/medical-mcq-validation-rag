import { useState } from 'react'
import { Link, useSearchParams } from 'react-router-dom'
import { OptionList } from '../../components/OptionList.jsx'
import { ErrorMessage, SourceLabel } from '../../components/Status.jsx'
import { useAction, useApi } from '../../hooks/useApi.js'
import { listSubjects, listTopics, requestGeneration } from '../../services/api.js'
import { useGeneration } from './useGeneration.js'

const sourceCount = (item) => item.verified_count + item.ai_checked_count
const noTopics = async () => ({ items: [] })

export function GenerationPage() {
  const [subjectId, setSubjectId] = useState('')
  const [topicId, setTopicId] = useState('')
  const [keyword, setKeyword] = useState('')
  // In the address, so that a reload or going back shows the question again.
  const [params, setParams] = useSearchParams()
  const requestId = params.get('request')
  const back = { to: `/generate?${params}`, label: 'Generate' }
  const generation = useGeneration(requestId)
  const active = generation?.status === 'queued' || generation?.status === 'running'
  const result = generation?.status === 'succeeded' ? generation.result : null
  const subjects = useApi(listSubjects, 'subjects')
  const topics = useApi(subjectId ? () => listTopics(subjectId) : noTopics, `topics-${subjectId}`)
  const generate = useAction(requestGeneration)
  const subject = subjects.data?.items.find((s) => String(s.subject_id) === subjectId)
  const topic = topics.data?.items.find((t) => String(t.topic_id) === topicId)
  const scope = topicId ? topic : subject
  const all = subjects.data?.items ?? []
  const groups = [
    ['Ready', all.filter((s) => sourceCount(s) > 0)],
    ['No checked questions yet', all.filter((s) => sourceCount(s) === 0)],
  ]

  const submit = async (e) => {
    e.preventDefault()
    setParams({})
    const requested = await generate.run({
      subject_id: Number(subjectId),
      topic_id: topicId ? Number(topicId) : null,
      keyword: keyword.trim() || null,
    })
    if (requested) setParams({ request: requested.generation_request_id })
  }

  return (
    <>
      <h2>Generate a question</h2>
      <p className="muted">The AI writes a new question from checked ones. This takes about a minute.</p>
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
            {groups.map(([label, items]) => items.length > 0 && (
              <optgroup key={label} label={label}>
                {items.map((s) => (
                  <option key={s.subject_id} value={s.subject_id}>
                    {s.name} ({sourceCount(s)} sources)
                  </option>
                ))}
              </optgroup>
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
          Keyword (optional, but gives better questions)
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
        {generation?.error && <p className="notice notice-error" role="alert">{generation.error}</p>}
        {active && (
          <p className="notice" role="status">
            {generation.status === 'running'
              ? 'The AI is writing your question. This takes about a minute.'
              : 'Waiting for the background worker. It finishes its current job first.'}{' '}
            You can keep using the app: the question is saved in the question bank.
          </p>
        )}
        <button type="submit" disabled={!scope || sourceCount(scope) === 0 || generate.busy || active}>
          {generate.busy || active ? 'Generating…' : 'Generate'}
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
                <Link to={`/questions/${s.question_id}`} state={{ back }}>{s.question_text}</Link>
                <SourceLabel verified={s.is_human_verified} />
              </li>
            ))}
          </ol>
          <Link className="button" to={`/questions/${result.question_id}`} state={{ back }}>Review this question</Link>
        </section>
      )}
    </>
  )
}
