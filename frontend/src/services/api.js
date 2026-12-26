import { getSession, setSession } from './session.js'

const BASE_URL =
  import.meta.env.VITE_API_BASE_URL ??
  // The built website is served by the API itself.
  (import.meta.env.DEV ? 'http://127.0.0.1:8000' : window.location.origin)

export class ApiError extends Error {
  constructor(status, code, message, details) {
    super(message)
    this.status = status
    this.code = code
    this.details = details ?? []
  }
}

async function request(path, { method = 'GET', body, params } = {}) {
  const url = new URL(`/api/v1${path}`, BASE_URL)
  for (const [key, value] of Object.entries(params ?? {})) {
    if (value !== undefined && value !== null && value !== '') url.searchParams.set(key, value)
  }
  const token = getSession()?.token
  const headers = {}
  if (body) headers['Content-Type'] = 'application/json'
  if (token) headers.Authorization = `Bearer ${token}`
  let response
  try {
    response = await fetch(url, {
      method,
      headers,
      body: body ? JSON.stringify(body) : undefined,
    })
  } catch {
    throw new ApiError(0, 'NETWORK', 'Cannot reach the backend. Check that it is running.')
  }
  const data = await response.json().catch(() => null)
  if (!response.ok) {
    const error = data?.error
    // Only if the session did not change meanwhile; sign-in failures have no token.
    if (response.status === 401 && token && token === getSession()?.token) setSession(null)
    throw new ApiError(
      response.status,
      error?.code ?? 'UNKNOWN',
      error?.message ?? 'The request failed.',
      error?.details,
    )
  }
  return data
}

const post = (path, body) => request(path, { method: 'POST', body })

export const signIn = (body) => post('/auth/sign-in', body)

export const startQuiz = (params) => request('/quiz', { params })
export const markQuiz = (body) => post('/quiz', body)

export const getOverview = () => request('/overview')
export const listSubjects = () => request('/subjects')
export const listTopics = (subjectId) => request(`/subjects/${subjectId}/topics`)

export const listQuestions = (params) => request('/questions/', { params })
export const getQuestion = (id) => request(`/questions/${id}`)
export const reviewQuestion = (id, body) => post(`/questions/${id}/review`, body)

export const getJob = (id) => request(`/jobs/${id}`)
export const getValidation = (id) => request(`/questions/${id}/validation`)
export const validateQuestion = (id) => post(`/questions/${id}/validate`)
export const validateBatch = (body) => post('/validation', body)

export const cancelValidation = () => post('/validation/cancel')

export const listCorrections = (params) => request('/corrections', { params })
export const getQuestionCorrections = (id) => request(`/questions/${id}/corrections`)
export const proposeCorrection = (id, body) => post(`/questions/${id}/corrections`, body)
export const decideCorrection = (id, body) => post(`/corrections/${id}/decision`, body)
export const applyCorrection = (id) => post(`/corrections/${id}/apply`)

export const requestGeneration = (body) => post('/generation', body)
export const getGeneration = (id) => request(`/generation/${id}`)
