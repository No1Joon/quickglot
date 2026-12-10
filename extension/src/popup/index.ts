import type { SettingsRequest, SettingsResponse, TargetChangedMessage } from '../shared/messages'

const NATIVE_APP = 'application.id'

const select = document.getElementById('target') as HTMLSelectElement
const hint = document.getElementById('hint') as HTMLParagraphElement
const label = document.getElementById('label') as HTMLLabelElement
const onDevice = document.getElementById('on-device') as HTMLParagraphElement
const packs = document.getElementById('packs') as HTMLParagraphElement

const t = (key: string, ...args: string[]) => browser.i18n.getMessage(key, args)

function showHint(key: string, error = false, ...args: string[]): void {
  hint.textContent = t(key, ...args)
  hint.classList.toggle('error', error)
}

label.textContent = t('popupTranslateInto')
const automaticOption = select.options[0]
if (automaticOption) automaticOption.textContent = t('popupAutomatic')
showHint('popupAutoHint')
onDevice.textContent = t('popupOnDevice')
packs.textContent = t('popupLanguagePacks')

let savedTarget = ''

async function settings(request: SettingsRequest): Promise<SettingsResponse | undefined> {
  try {
    return await browser.runtime.sendNativeMessage(NATIVE_APP, request) as SettingsResponse | undefined
  } catch {
    return undefined
  }
}

async function save(target: string): Promise<boolean> {
  const response = await settings({ type: 'setTarget', target })
  if (response?.ok === true && typeof response.target === 'string') {
    savedTarget = response.target
    if (savedTarget === target) {
      const message: TargetChangedMessage = { type: 'targetChanged' }
      void browser.runtime.sendMessage(message).catch(() => {})
      return true
    }
  } else {
    const current = await settings({ type: 'target' })
    if (current?.ok === true && typeof current.target === 'string') savedTarget = current.target
  }
  return false
}

async function load(): Promise<void> {
  const response = await settings({ type: 'settings' })
  if (response?.ok !== true || typeof response.target !== 'string' || !Array.isArray(response.languages)) {
    showHint('popupSettingsFailed', true)
    return
  }

  for (const language of response.languages) {
    const option = document.createElement('option')
    option.value = language.code
    option.textContent = language.name
    select.append(option)
  }

  savedTarget = response.target
  select.value = savedTarget
  if (savedTarget && select.value !== savedTarget) {
    const missingTarget = savedTarget
    const cleared = await save('')
    select.value = savedTarget
    if (cleared) showHint('popupLanguageGone', true, missingTarget)
    else showHint('popupSaveFailed', true)
  } else {
    showHint(savedTarget ? 'popupPinnedHint' : 'popupAutoHint')
  }
  select.disabled = false
}

select.addEventListener('change', async () => {
  select.disabled = true
  const saved = await save(select.value)
  select.value = savedTarget
  if (saved) showHint(savedTarget ? 'popupPinnedHint' : 'popupAutoHint')
  else showHint('popupSaveFailed', true)
  select.disabled = false
})

void load()
