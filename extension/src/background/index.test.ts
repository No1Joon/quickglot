import assert from 'node:assert/strict'
import { test } from 'node:test'
import { runInNewContext } from 'node:vm'
import { build } from 'esbuild'
import type { TargetChangedMessage, TranslateRequest, TranslateResponse } from '../shared/messages.ts'

const bundled = build({ entryPoints: ['extension/src/background/index.ts'], bundle: true, write: false })

test('automatic target is resolved again when a language pack becomes available', async () => {
  const harness = await background()
  assert.equal((await harness.translate('日本語の文章です。'))?.target, 'en')
  harness.state.automaticTarget = 'ko'
  assert.equal((await harness.translate('日本語の文章です。'))?.target, 'ko')
  assert.deepEqual(harness.requests.map(request => request.type), ['translate', 'translate'])
})

test('pinned results are reused only while the pinned language is current', async () => {
  const harness = await background()
  harness.state.pinned = 'ko'
  const text = '日本語の文章です。'
  assert.equal((await harness.translate(text))?.target, 'ko')
  assert.equal((await harness.translate(text))?.target, 'ko')
  harness.state.pinned = 'fr'
  assert.equal((await harness.translate(text))?.target, 'fr')
  harness.targetChanged()
  assert.equal((await harness.translate(text))?.target, 'fr')
  assert.deepEqual(harness.requests.map(request => request.type), [
    'translate', 'target', 'target', 'translate', 'translate',
  ])
})

test('the native handler receives the whole selection across the former cap', async () => {
  const harness = await background()
  const text = 'a'.repeat(4999) + '👩‍💻. Last sentence.'
  await harness.translate(text)
  assert.equal(harness.requests[0]?.text, text)
})

async function background() {
  const state = { pinned: '', automaticTarget: 'en' }
  const requests: Array<{ type: string; text?: string }> = []
  let listener!: (request: TranslateRequest | TargetChangedMessage) => Promise<TranslateResponse> | undefined
  runInNewContext((await bundled).outputFiles![0]!.text, {
    performance,
    console: { debug() {} },
    browser: { runtime: {
      onMessage: { addListener: (callback: typeof listener) => { listener = callback } },
      sendNativeMessage: async (_: string, request: { type: string; text?: string }) => {
        requests.push(request)
        if (request.type === 'target') return { ok: true, target: state.pinned }
        return { ok: true, source: 'ja', target: state.pinned || state.automaticTarget, pinned: state.pinned }
      },
    } },
  })
  return {
    requests,
    state,
    translate: async (text: string) => {
      const result = await listener({ type: 'translate', text })
      return result?.ok ? result : undefined
    },
    targetChanged: () => listener({ type: 'targetChanged' }),
  }
}
