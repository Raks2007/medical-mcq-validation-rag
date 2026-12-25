import { useSyncExternalStore } from 'react'
import { getSession, subscribe } from '../services/session.js'

/** The signed-in account, or null. */
export const useSession = () => useSyncExternalStore(subscribe, getSession)

/** Whether to show a control. The backend enforces the permission. */
export const useCan = (permission) => useSession()?.permissions.includes(permission) ?? false
