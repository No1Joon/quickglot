import assert from 'node:assert/strict'
import { test } from 'node:test'
import { setImmediate } from 'node:timers/promises'
import { runInNewContext } from 'node:vm'
import { build } from 'esbuild'
import type { SettingsRequest, SettingsResponse } from '../shared/messages.ts'

const bundled = build({ entryPoints: ['extension/src/popup/index.ts'], bundle: true, write: false })

test('popup waits for a confirmed write before updating the hint and notifying the worker', async () => {
  let confirm!: (response: SettingsResponse) => void
  const harness = await popup(() => new Promise(resolve => { confirm = resolve }))
  const pending = harness.choose('ko')
  assert.equal(harness.select.disabled, true)
  assert.deepEqual(harness.notifications, [])
  confirm({ ok: true, target: 'ko', languages: [] })
  await pending
  assert.equal(harness.select.value, 'ko')
  assert.equal(harness.select.disabled, false)
  assert.equal(harness.hint.textContent, 'popupPinnedHint')
  assert.deepEqual(harness.notifications, ['targetChanged'])
})

test('popup restores the returned language when the native write reports a different value', async () => {
  const harness = await popup(async () => ({ ok: true, target: 'en', languages: [] }))
  await harness.choose('ko')
  assert.equal(harness.select.value, 'en')
  assert.equal(harness.hint.textContent, 'popupSaveFailed')
  assert.deepEqual(harness.notifications, [])
})

test('popup re-reads the current target after a rejected write', async () => {
  const harness = await popup(async () => { throw new Error('bridge disconnected') })
  harness.state.current = ''
  await harness.choose('ko')
  assert.equal(harness.select.value, '')
  assert.equal(harness.select.disabled, false)
  assert.equal(harness.hint.textContent, 'popupSaveFailed')
  assert.deepEqual(harness.notifications, [])
})

async function popup(write: () => Promise<SettingsResponse>) {
  let onChange!: () => Promise<void>
  const options = [{ value: '', textContent: '' }]
  const select = {
    value: '', disabled: true, options,
    append: (option: typeof options[number]) => options.push(option),
    addEventListener: (_: string, listener: typeof onChange) => { onChange = listener },
  }
  const hint = { textContent: '', classList: { toggle() {} } }
  const fields = new Map<string, object>([['target', select], ['hint', hint]])
  const state = { current: 'en' }
  const notifications: string[] = []
  runInNewContext((await bundled).outputFiles![0]!.text, {
    document: { getElementById: (id: string) => fields.get(id) ?? {}, createElement: () => ({}) },
    browser: {
      i18n: { getMessage: (key: string) => key },
      runtime: {
        sendNativeMessage: async (_: string, request: SettingsRequest) => {
          if (request.type === 'setTarget') return write()
          return { ok: true, target: state.current, languages: [
            { code: 'en', name: 'English' }, { code: 'ko', name: '한국어' },
          ] }
        },
        sendMessage: async (message: { type: string }) => { notifications.push(message.type) },
      },
    },
  })
  await setImmediate()
  return { select, hint, state, notifications, choose: (value: string) => {
    select.value = value
    return onChange()
  } }
}
