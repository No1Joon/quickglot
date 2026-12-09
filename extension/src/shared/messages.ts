/** Keep in sync with SafariWebExtensionHandler.swift. */

export type SettingsRequest =
  | { type: 'settings' }
  | { type: 'target' }
  | { type: 'setTarget'; target: string }

export type TargetChangedMessage = { type: 'targetChanged' }

export interface Language {
  code: string
  name: string
}

/** Answers `settings`, `target` and `setTarget`; only `settings` fills `languages`. */
export type SettingsResponse =
  | { ok: true; target: string; languages: Language[] }
  | { ok: false; message: string }

export interface TranslateRequest {
  type: 'translate'
  text: string
}

export type TranslateFailure =
  /** Language pair is supported but not downloaded — the container app must fetch it. */
  | 'notInstalled'
  /** Apple's models don't cover this pair. */
  | 'unsupported'
  /** Source language could not be identified from the selection. */
  | 'undetectable'
  | 'sameLanguage'
  | 'unknown'

export type TranslateResponse =
  | {
      ok: true
      text: string
      source: string
      target: string
      /** The pinned target this answer was produced under; empty for automatic. */
      pinned: string
    }
  | { ok: false; error: TranslateFailure; message: string; source?: string }

export const MAX_CACHED_TEXT_LENGTH = 5000
