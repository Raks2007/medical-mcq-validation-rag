// Runs the real website in a simulated browser. Only the network is faked.
import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { afterEach, beforeEach, expect, test, vi } from 'vitest'
import App from '../src/App.jsx'
import { setSession } from '../src/services/session.js'

const PERMISSIONS = {
  user: ['take_test'],
  reviewer: ['take_test', 'read', 'generate', 'create', 'validate', 'review'],
}

const OVERVIEW = {
  questions_by_status: { pending_validation: 10, flagged: 2, validated: 3, corrected: 1 },
  ai_checked_questions: 4,
  generated_questions: 5,
  open_corrections: 6,
  open_jobs: 0,
  open_checks: 0,
  indexed_questions: 8,
}

const SUBJECTS = {
  items: [
    { subject_id: 1, name: 'Skin', question_count: 9, verified_count: 5, ai_checked_count: 4 },
    { subject_id: 2, name: 'Surgery', question_count: 7, verified_count: 0, ai_checked_count: 0 },
  ],
}

const QUESTION = {
  question_id: 7,
  source_type: 'medmcqa',
  question_text: 'Which drug treats scabies?',
  explanation: 'Ivermectin is given by mouth.',
  subject_name: 'Skin',
  topic_name: null,
  status: 'pending_validation',
  is_ai_checked: true,
  is_human_verified: false,
  content_version: 1,
  options: ['Ivermectin', 'Aspirin', 'Insulin', 'Digoxin'].map((text, i) => ({
    option_label: 'ABCD'[i],
    option_text: text,
    is_correct: i === 0,
  })),
  sources: [],
  revisions: [],
}

const QUIZ = [1, 2].map((n) => ({
  question_id: n, content_version: n === 1 ? 1 : 3, question_text: `Quiz question ${n}?`,
  options: { A: `a${n}`, B: `b${n}`, C: `c${n}`, D: `d${n}` },
}))

let routes
let calls

/** Sets the answer of e.g. 'GET /overview': a body, [status, body] or a function. */
const answer = (route, value) => {
  routes[route] = value
}
const called = (route) => calls.filter((c) => c.route === route)

function openAs(role, path = '/') {
  setSession({
    name: 'Dr Web',
    role,
    permissions: PERMISSIONS[role],
    token: 'secret-token',
    expires_at: Date.now() / 1000 + 3600,
  })
  window.history.pushState({}, '', path)
  render(<App />)
  return userEvent.setup()
}

beforeEach(() => {
  // Missing in the simulated browser. New browsers return a promise.
  window.scrollTo = vi.fn(() => Promise.resolve())
  calls = []
  routes = {
    'GET /overview': OVERVIEW,
    'GET /subjects': SUBJECTS,
    'GET /subjects/1/topics': { items: [] },
    'GET /subjects/2/topics': { items: [] },
    'GET /questions/': { total: 1, items: [{ ...QUESTION }] },
    'GET /questions/7': QUESTION,
    'GET /questions/7/validation': { results: [] },
    'GET /questions/7/corrections': { items: [] },
    'GET /corrections': { total: 0, items: [] },
  }
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url, options) => {
      const route = `${options.method} ${url.pathname.replace('/api/v1', '')}`
      const call = {
        route,
        params: Object.fromEntries(url.searchParams),
        body: options.body && JSON.parse(options.body),
        headers: options.headers,
      }
      calls.push(call)
      let value = routes[route]
      if (typeof value === 'function') value = value(call)
      if (value === undefined) throw new Error(`No answer set for ${route}`)
      const [status, body] = Array.isArray(value) ? value : [200, value]
      return new Response(JSON.stringify(body), { status })
    }),
  )
})

afterEach(() => {
  cleanup()
  setSession(null)
  vi.unstubAllGlobals()
})

test('a wrong password shows the message and keeps the sign-in page', async () => {
  answer('POST /auth/sign-in', [401, { error: { code: 'X', message: 'Wrong name or password.' } }])
  render(<App />)
  const user = userEvent.setup()
  await user.type(screen.getByLabelText('Name'), 'Dr Web')
  await user.type(screen.getByLabelText('Password'), 'nope')
  await user.click(screen.getByRole('button', { name: 'Sign in' }))
  expect((await screen.findByRole('alert')).textContent).toBe('Wrong name or password.')
  expect(screen.getByRole('button', { name: 'Sign in' })).toBeTruthy()
})

test('signing in opens the app and sends the token with every request', async () => {
  window.history.pushState({}, '', '/')
  answer('POST /auth/sign-in', {
    name: 'Dr Web', role: 'user', permissions: PERMISSIONS.user, token: 't1',
    expires_at: Date.now() / 1000 + 3600,
  })
  render(<App />)
  const user = userEvent.setup()
  await user.type(screen.getByLabelText('Name'), 'Dr Web')
  await user.type(screen.getByLabelText('Password'), 'right')
  await user.click(screen.getByRole('button', { name: 'Sign in' }))
  answer('GET /quiz', { questions: QUIZ })
  await user.click(await screen.findByRole('button', { name: 'Start test' }))
  await screen.findByText(/Question 1 of 2/)
  expect(called('GET /quiz')[0].headers.Authorization).toBe('Bearer t1')
})

test('an expired session returns to the sign-in page', async () => {
  answer('GET /overview', [401, { error: { code: 'NOT_SIGNED_IN', message: 'Sign in.' } }])
  openAs('reviewer')
  expect(await screen.findByRole('button', { name: 'Sign in' })).toBeTruthy()
})

test('a stopped backend is explained instead of showing a blank page', async () => {
  fetch.mockRejectedValue(new TypeError('failed'))
  openAs('reviewer')
  expect((await screen.findByRole('alert')).textContent).toMatch(/Cannot reach the backend/)
})

test('the home page leads with ready questions and still shows the unreviewed ones', async () => {
  openAs('reviewer')
  const card = async (label) => (await screen.findByText(label)).closest('a')
  expect((await card('Ready for tests')).textContent).toBe('8Ready for tests') // 4 + 3 + 1
  expect(screen.getByText(/holds 16 questions/)).toBeTruthy()
  expect(screen.getByRole('link', { name: /Check questions.*6 not reviewed yet/ })).toBeTruthy() // 10 less 4
  expect((await card('AI-checked')).textContent).toBe('4AI-checked')
  expect((await card('Human verified')).textContent).toBe('3Human verified')
})

test('an AI-checked question is labelled, and never as verified', async () => {
  openAs('reviewer', '/questions/7')
  await screen.findByRole('heading', { name: QUESTION.question_text })
  expect(screen.getByText('AI-checked')).toBeTruthy()
  expect(screen.queryByText('Human verified')).toBeNull()
  expect(screen.getByText(/has not been verified by a human/)).toBeTruthy()
})

test('a reviewer sees the review controls and can also take a test', async () => {
  openAs('reviewer', '/questions/7')
  expect(await screen.findByRole('button', { name: 'Verify question' })).toBeTruthy()
  expect(screen.getByRole('button', { name: 'Run AI check' })).toBeTruthy()
  expect(screen.getByRole('link', { name: 'Test' })).toBeTruthy()
})

test('a user sees only the test: no menu, subjects, topics or other pages', async () => {
  openAs('user')
  await screen.findByRole('heading', { name: 'Take a test' })
  expect(screen.queryAllByRole('link')).toEqual([])
  expect(screen.queryByText(/subject|topic/i)).toBeNull()
  expect(calls).toEqual([])
  for (const path of ['/questions', '/questions/7', '/review', '/generate']) {
    cleanup()
    openAs('user', path)
    expect(await screen.findByRole('heading', { name: 'Page not found' })).toBeTruthy()
  }
  expect(calls).toEqual([])
})

test('answers are kept while moving, sent once, and then explained', async () => {
  answer('GET /quiz', { questions: QUIZ })
  answer('POST /quiz', {
    score: 1, total: 2, withdrawn: 0,
    results: [
      { ...QUIZ[0], chosen: 'B', correct_option: 'B', is_correct: true, is_human_verified: true, explanation: 'Because one.' },
      { ...QUIZ[1], chosen: null, correct_option: 'A', is_correct: false, is_human_verified: false, explanation: null },
    ],
  })
  const user = openAs('user')
  await user.selectOptions(await screen.findByLabelText('Number of questions'), '5')
  await user.click(screen.getByRole('button', { name: 'Start test' }))
  await user.click(await screen.findByRole('radio', { name: /B b1/ }))
  expect(screen.queryByText(/expected answer|Explanation/)).toBeNull()
  await user.click(screen.getByRole('button', { name: 'Next' }))
  expect(screen.getByText('Not answered: 1. Unanswered questions count as wrong.')).toBeTruthy()
  await user.click(screen.getByRole('button', { name: 'Previous' }))
  expect(screen.getByRole('radio', { name: /B b1/ }).checked).toBe(true)
  await user.click(screen.getByRole('button', { name: 'Next' }))
  await user.click(screen.getByRole('button', { name: 'Submit test' }))
  expect(await screen.findByText('1 of 2 correct')).toBeTruthy()
  expect(called('GET /quiz')[0].params).toEqual({ count: '5' })
  expect(called('POST /quiz')[0].body).toEqual({ answers: [
    { question_id: 1, content_version: 1, chosen: 'B' },
    { question_id: 2, content_version: 3, chosen: null },
  ] })
  expect(screen.getByText('Because one.')).toBeTruthy()
  expect(screen.getAllByText('expected answer').length).toBe(2)
  expect(screen.getAllByText(/No person has verified this answer/).length).toBe(1)
  await user.click(screen.getByRole('button', { name: 'Take another test' }))
  expect(screen.getByRole('button', { name: 'Start test' })).toBeTruthy()
})

test('a failed submission keeps the answers', async () => {
  answer('GET /quiz', { questions: QUIZ.slice(0, 1) })
  answer('POST /quiz', [503, { error: { code: 'X', message: 'Try again.' } }])
  const user = openAs('user')
  await user.click(await screen.findByRole('button', { name: 'Start test' }))
  await user.click(await screen.findByRole('radio', { name: /B b1/ }))
  await user.click(screen.getByRole('button', { name: 'Submit test' }))
  expect((await screen.findByRole('alert')).textContent).toBe('Try again.')
  expect(screen.getByRole('radio', { name: /B b1/ }).checked).toBe(true)
})

test('an empty question bank is explained', async () => {
  answer('GET /quiz', [409, { error: { code: 'NO_QUIZ_QUESTIONS', message: 'No questions are ready.' } }])
  const user = openAs('user')
  await user.click(await screen.findByRole('button', { name: 'Start test' }))
  expect((await screen.findByRole('alert')).textContent).toBe('No questions are ready.')
})

test('verifying sends the version the reviewer looked at', async () => {
  answer('POST /questions/7/review', { status: 'validated' })
  const user = openAs('reviewer', '/questions/7')
  await user.click(await screen.findByRole('button', { name: 'Verify question' }))
  await waitFor(() => expect(called('GET /questions/7').length).toBe(2)) // reloaded
  expect(called('POST /questions/7/review')[0].body).toEqual({
    decision: 'verify', note: null, content_version: 1,
  })
})

test('a correction sends only what changed', async () => {
  answer('POST /questions/7/corrections', { status: 'pending' })
  const user = openAs('reviewer', '/questions/7')
  await user.click(await screen.findByText('Propose a correction'))
  const submit = screen.getByRole('button', { name: 'Submit suggestion' })
  expect(submit.disabled).toBe(true)
  const box = screen.getByLabelText('Explanation')
  await user.clear(box)
  await user.type(box, 'Better text.')
  await user.click(submit)
  await waitFor(() => expect(called('POST /questions/7/corrections').length).toBe(1))
  expect(called('POST /questions/7/corrections')[0].body).toEqual({
    explanation: 'Better text.', note: null, content_version: 1,
  })
})

test('applying a correction asks for confirmation first', async () => {
  answer('GET /corrections', {
    total: 1,
    items: [{
      correction_id: 3, question_id: 7, status: 'approved', model_name: 'human-review',
      question_text: QUESTION.question_text, proposed_changes: { correct_option: 'B' },
      validation_details: { validator_type: 'human', reviewer: 'Dr Web' },
    }],
  })
  answer('POST /corrections/3/apply', { outcome: 'applied' })
  const user = openAs('reviewer', '/review')
  await user.click(await screen.findByRole('button', { name: 'Apply to question' }))
  expect(called('POST /corrections/3/apply').length).toBe(0)
  await user.click(screen.getByRole('button', { name: 'Change the question' }))
  await waitFor(() => expect(called('POST /corrections/3/apply').length).toBe(1))
})

test('suggestions can be filtered by who made them', async () => {
  const user = openAs('reviewer', '/review')
  await user.selectOptions(await screen.findByLabelText('Suggested by'), 'human')
  await waitFor(() => expect(called('GET /corrections').at(-1).params).toMatchObject({
    status: 'pending', proposed_by: 'human',
  }))
})

test('the AI-checked filter and the batch size depend on the choices', async () => {
  answer('POST /validation', { queued: 0 })
  const user = openAs('reviewer', '/questions')
  await screen.findByRole('button', { name: 'AI-check next 10' })
  await user.selectOptions(screen.getByLabelText('Status'), 'ai_checked')
  await waitFor(() => expect(called('GET /questions/').at(-1).params.ai_checked).toBe('true'))
  await within(screen.getByLabelText('Subject')).findByText('Skin (9)')
  await user.selectOptions(screen.getByLabelText('Subject'), '1')
  await user.click(await screen.findByRole('button', { name: 'AI-check up to 100 in this subject' }))
  expect(await screen.findByText(/already been checked/)).toBeTruthy()
  expect(called('POST /validation')[0].body).toEqual({ limit: 100, subject_id: 1 })
})

test('running checks show progress and can be stopped', async () => {
  let left = 12
  answer('GET /overview', () => ({ ...OVERVIEW, open_checks: left }))
  answer('POST /validation/cancel', () => {
    left = 0
    return { cancelled: 12 }
  })
  const user = openAs('reviewer', '/questions')
  expect(await screen.findByText(/AI checks left: 12. About 5 min/)).toBeTruthy()
  await user.click(screen.getByRole('button', { name: 'Stop checking' }))
  await waitFor(() => expect(screen.queryByText(/AI checks left/)).toBeNull())
})

test('a subject without sources cannot be used to generate', async () => {
  const user = openAs('reviewer', '/generate')
  await screen.findByRole('option', { name: 'Skin (9 sources)' })
  await user.selectOptions(screen.getByLabelText('Subject'), '2')
  expect(await screen.findByText(/no checked questions yet/)).toBeTruthy()
  expect(screen.getByRole('button', { name: 'Generate' }).disabled).toBe(true)
})

test('a generated question shows its warning and labels each source', async () => {
  answer('POST /generation', { generation_request_id: 5 })
  answer('GET /generation/5', () => ({
    status: called('GET /generation/5').length === 1 ? 'running' : 'succeeded', error: null, result: {
    keyword_covered: false, keyword_used: false, question_id: 9, question: 'New question?', options: { A: 'a', B: 'b', C: 'c', D: 'd' },
    correct_option: 'B', detailed_explanation: 'Because.',
    sources: [
      { question_id: 1, question_text: 'First source', is_human_verified: true },
      { question_id: 2, question_text: 'Second source', is_human_verified: false },
    ],
  } }))
  const user = openAs('reviewer', '/generate')
  await screen.findByRole('option', { name: 'Skin (9 sources)' })
  await user.selectOptions(screen.getByLabelText('Subject'), '1')
  await user.type(screen.getByLabelText(/^Keyword/), ' scabies ')
  await user.click(screen.getByRole('button', { name: 'Generate' }))
  expect(await screen.findByText(/The AI is writing your question/)).toBeTruthy()
  expect(screen.getByRole('button', { name: 'Generating…' }).disabled).toBe(true)
  expect(await screen.findByText(/AI-generated and not verified/, {}, { timeout: 4000 })).toBeTruthy()
  expect(window.location.search).toBe('?request=5')
  expect(screen.getByText(/does not name your keyword/)).toBeTruthy()
  expect(screen.getByText(/None of the sources is closely about your keyword/)).toBeTruthy()
  expect(called('POST /generation')[0].body).toEqual({
    subject_id: 1, topic_id: null, keyword: 'scabies',
  })
  expect(screen.getByText('First source').closest('li').textContent).toMatch(/human verified/)
  expect(screen.getByText('Second source').closest('li').textContent).toMatch(/AI-checked/)
})

test('a failed generation shows why and lets the person try again', async () => {
  answer('POST /generation', { generation_request_id: 5 })
  answer('GET /generation/5', { status: 'failed', error: 'Too close to another.', result: null })
  const user = openAs('reviewer', '/generate')
  await screen.findByRole('option', { name: 'Skin (9 sources)' })
  await user.selectOptions(screen.getByLabelText('Subject'), '1')
  await user.click(screen.getByRole('button', { name: 'Generate' }))
  expect((await screen.findByRole('alert')).textContent).toBe('Too close to another.')
  expect(screen.getByRole('button', { name: 'Generate' }).disabled).toBe(false)
})

test('an unknown address shows a message', async () => {
  openAs('user', '/nowhere')
  expect(await screen.findByRole('heading', { name: 'Page not found' })).toBeTruthy()
})

test('the menu shows how many suggestions wait, and follows the work', async () => {
  let open = 6
  answer('GET /overview', () => ({ ...OVERVIEW, open_corrections: open }))
  const user = openAs('reviewer')
  await user.click(await screen.findByRole('link', { name: 'Review, 6 waiting' }))
  await screen.findByRole('heading', { name: 'Review suggestions' })
  open = 0
  await user.click(screen.getByRole('link', { name: 'Question bank' }))
  expect(await screen.findByRole('link', { name: 'Review' })).toBeTruthy()
})

test('every menu entry and every step on the home page opens its page', async () => {
  const user = openAs('reviewer')
  const visit = async (link, heading) => {
    await user.click(await screen.findByRole('link', { name: link }))
    expect(await screen.findByRole('heading', { name: heading })).toBeTruthy()
  }
  const pages = ['Question bank', 'Review suggestions', 'Generate a question', 'Take a test']
  const menu = ['Question bank', /^Review, /, 'Generate', 'Test']
  const steps = [/^Check questions/, /^Review suggestions/, /^Generate a question/, /^Take a test/]
  for (const links of [menu, steps]) {
    for (const [i, page] of pages.entries()) {
      await visit(links[i], page)
      await visit('Home', /ready for tests/)
    }
  }
})

test('going back from a question keeps the filters and starts at the top', async () => {
  const user = openAs('reviewer', '/questions?status=flagged&subject_id=1')
  await user.click(await screen.findByRole('link', { name: QUESTION.question_text }))
  await user.click(await screen.findByRole('link', { name: '← Back to Question bank' }))
  await screen.findByRole('heading', { name: 'Question bank' })
  expect(window.location.search).toBe('?status=flagged&subject_id=1')
  expect(called('GET /questions/').at(-1).params).toMatchObject({ status: 'flagged', subject_id: '1' })
  expect(window.scrollTo).toHaveBeenLastCalledWith(0, 0)
})

test('going back from a suggestion returns to the same review list', async () => {
  answer('GET /corrections', {
    total: 1,
    items: [{
      correction_id: 3, question_id: 7, status: 'pending', model_name: 'm',
      question_text: QUESTION.question_text, proposed_changes: { correct_option: 'B' },
      validation_details: { validator_type: 'llm' },
    }],
  })
  const user = openAs('reviewer', '/review?status=pending&proposed_by=ai')
  await user.click(await screen.findByRole('link', { name: QUESTION.question_text }))
  await user.click(await screen.findByRole('link', { name: '← Back to Review' }))
  await screen.findByRole('heading', { name: 'Review suggestions' })
  expect(called('GET /corrections').at(-1).params).toMatchObject({ status: 'pending', proposed_by: 'ai' })
})

test('filters can be cleared at once', async () => {
  const user = openAs('reviewer', '/questions?status=flagged&search=drug')
  await user.click(await screen.findByRole('button', { name: 'Clear filters' }))
  await waitFor(() => expect(window.location.search).toBe(''))
  expect(screen.getByLabelText('Search question text').value).toBe('')
  expect(screen.queryByRole('button', { name: 'Clear filters' })).toBeNull()
})

test('subjects that can be used are listed first', async () => {
  openAs('reviewer', '/generate')
  await screen.findByRole('option', { name: 'Skin (9 sources)' })
  const groups = [...screen.getByLabelText('Subject').querySelectorAll('optgroup')]
  expect(groups.map((g) => [g.label, g.textContent])).toEqual([
    ['Ready', 'Skin (9 sources)'],
    ['No checked questions yet', 'Surgery (0 sources)'],
  ])
})

test('the numbers in a test jump to a question and show what is answered', async () => {
  answer('GET /quiz', { questions: QUIZ })
  const user = openAs('user')
  await user.click(await screen.findByRole('button', { name: 'Start test' }))
  await user.click(await screen.findByRole('button', { name: 'Question 2, not answered' }))
  await user.click(screen.getByRole('radio', { name: /C c2/ }))
  expect(screen.getByText(/Question 2 of 2 · 1 answered/)).toBeTruthy()
  expect(screen.getByRole('button', { name: 'Question 2, answered' })).toBeTruthy()
  await user.click(screen.getByRole('button', { name: 'Question 1, not answered' }))
  expect(screen.getByText('Quiz question 1?')).toBeTruthy()
})

test('a longer list can be paged', async () => {
  answer('GET /questions/', { total: 45, items: [{ ...QUESTION }] })
  const user = openAs('reviewer', '/questions')
  await user.click(await screen.findByRole('button', { name: 'Next' }))
  await waitFor(() => expect(called('GET /questions/').at(-1).params.offset).toBe('20'))
  expect(await screen.findByText('21–40 of 45')).toBeTruthy()
})

test('a single AI check runs and reloads the question', async () => {
  answer('POST /questions/7/validate', { job_id: 5 })
  answer('GET /jobs/5', { job_id: 5, status: 'succeeded', attempts: 1 })
  const user = openAs('reviewer', '/questions/7')
  await user.click(await screen.findByRole('button', { name: 'Run AI check' }))
  expect(await screen.findByText('Waiting for the background worker.')).toBeTruthy()
  await waitFor(() => expect(called('GET /questions/7').length).toBe(2), { timeout: 4000 })
})

test('flagging, rejecting and deciding a suggestion send the choice', async () => {
  const correction = {
    correction_id: 3, question_id: 7, status: 'pending', model_name: 'm', base_content_version: 1,
    proposed_changes: { correct_option: 'B' }, validation_details: { validator_type: 'llm' },
  }
  answer('GET /questions/7/corrections', { items: [correction] })
  answer('POST /questions/7/review', { status: 'flagged' })
  answer('POST /corrections/3/decision', { status: 'rejected' })
  const user = openAs('reviewer', '/questions/7')
  expect((await screen.findByRole('button', { name: 'Verify question' })).disabled).toBe(true)
  await user.click(screen.getByRole('button', { name: 'Flag' }))
  await waitFor(() => expect(called('GET /questions/7').length).toBe(2))
  await user.click(await screen.findByRole('button', { name: 'Reject question' }))
  await waitFor(() => expect(called('GET /questions/7').length).toBe(3))
  expect(called('POST /questions/7/review').map((c) => c.body.decision)).toEqual(['flag', 'reject'])
  await user.click(await screen.findByRole('button', { name: 'Reject suggestion' }))
  await waitFor(() => expect(called('POST /corrections/3/decision')[0].body.decision).toBe('rejected'))
})

test('signing out returns to the sign-in page', async () => {
  const user = openAs('user')
  await user.click(await screen.findByRole('button', { name: 'Sign out' }))
  expect(screen.getByRole('button', { name: 'Sign in' })).toBeTruthy()
  expect(sessionStorage.length).toBe(0)
})

test('the review page leads to generated questions that wait for a person', async () => {
  const user = openAs('reviewer', '/review')
  await user.click(await screen.findByRole('link', { name: /^AI-generated questions waiting/ }))
  await screen.findByRole('heading', { name: 'Question bank' })
  expect(called('GET /questions/').at(-1).params)
    .toMatchObject({ source_type: 'generated', status: 'pending_validation' })
})

test('a generation request that is refused at once shows why', async () => {
  answer('POST /generation', [429, { error: { code: 'X', message: 'Wait for one to finish.' } }])
  const user = openAs('reviewer', '/generate')
  await screen.findByRole('option', { name: 'Skin (9 sources)' })
  await user.selectOptions(screen.getByLabelText('Subject'), '1')
  await user.click(screen.getByRole('button', { name: 'Generate' }))
  expect((await screen.findByRole('alert')).textContent).toBe('Wait for one to finish.')
})

test('a broken connection does not end the wait for a generated question', async () => {
  answer('GET /generation/5', () => (called('GET /generation/5').length === 1
    ? [502, null]
    : { status: 'failed', error: 'Reason.', result: null }))
  openAs('reviewer', '/generate?request=5') // as after a reload
  expect(await screen.findByText(/Waiting for the background worker/)).toBeTruthy()
  expect((await screen.findByRole('alert', {}, { timeout: 4000 })).textContent).toBe('Reason.')
})
