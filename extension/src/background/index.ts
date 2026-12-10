import {
  MAX_CACHED_TEXT_LENGTH,
  type SettingsRequest,
  type SettingsResponse,
  type TargetChangedMessage,
  type TranslateRequest,
  type TranslateResponse,
} from '../shared/messages'

const NATIVE_APP = 'application.id'
const CACHE_LIMIT = 200
const cache = new Map<string, Extract<TranslateResponse, { ok: true }>>()

function remember(text: string, response: TranslateResponse): void {
  // Automatic results depend on installed packs as well as the shared setting.
  if (!response.ok || !response.pinned || text.length > MAX_CACHED_TEXT_LENGTH) return
  cache.delete(text)
  if (cache.size >= CACHE_LIMIT) {
    const oldest = cache.keys().next().value
    if (oldest !== undefined) cache.delete(oldest)
  }
  cache.set(text, response)
}

async function currentPinned(): Promise<string | undefined> {
  try {
    const request: SettingsRequest = { type: 'target' }
    const response = await browser.runtime.sendNativeMessage(NATIVE_APP, request) as SettingsResponse | undefined
    return response?.ok ? response.target : undefined
  } catch {
    return undefined
  }
}

async function translate(request: TranslateRequest): Promise<TranslateResponse> {
  const started = performance.now()
  const hit = cache.get(request.text)
  if (hit) {
    const pinned = await currentPinned()
    console.debug(`[QuickGlot] cached target check ${Math.round(performance.now() - started)}ms`)
    if (cache.get(request.text) === hit) {
      if (pinned === hit.pinned) return hit
      cache.delete(request.text)
    }
  }

  try {
    const nativeStarted = performance.now()
    const response = await browser.runtime.sendNativeMessage(NATIVE_APP, request) as TranslateResponse | undefined
    console.debug(`[QuickGlot] native translation ${Math.round(performance.now() - nativeStarted)}ms`)
    if (typeof response?.ok !== 'boolean') {
      return { ok: false, error: 'unknown', message: 'Malformed native response' }
    }
    remember(request.text, response)
    return response
  } catch (error) {
    return {
      ok: false,
      error: 'unknown',
      message: error instanceof Error ? error.message : String(error),
    }
  }
}

browser.runtime.onMessage.addListener(
  (message: unknown): Promise<TranslateResponse> | undefined => {
    const request = message as TranslateRequest | TargetChangedMessage | undefined
    if (request?.type === 'targetChanged') cache.clear()
    if (request?.type !== 'translate') return undefined

    const text = typeof request.text === 'string' ? request.text.trim() : ''
    if (!text) {
      return Promise.resolve({ ok: false, error: 'undetectable', message: 'Empty selection' })
    }

    return translate({ type: 'translate', text })
  },
)
