const BASE_URL = import.meta.env.VITE_API_BASE_URL ?? 'http://127.0.0.1:8000'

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
  let response
  try {
    response = await fetch(url, {
      method,
      headers: body ? { 'Content-Type': 'application/json' } : undefined,
      body: body ? JSON.stringify(body) : undefined,
    })
  } catch {
    throw new ApiError(0, 'NETWORK', 'Cannot reach the backend. Check that it is running.')
  }
  const data = await response.json().catch(() => null)
  if (!response.ok) {
    const error = data?.error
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

export const listCorrections = (params) => request('/corrections', { params })
export const getQuestionCorrections = (id) => request(`/questions/${id}/corrections`)
export const proposeCorrection = (id, body) => post(`/questions/${id}/corrections`, body)
export const decideCorrection = (id, body) => post(`/corrections/${id}/decision`, body)
export const applyCorrection = (id, body) => post(`/corrections/${id}/apply`, body)

export const generateQuestion = (body) => post('/generation', body)
