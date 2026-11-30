import { useEffect, useRef, useState, type FormEvent, type KeyboardEvent, type RefObject } from 'react'
import { closeNewPlaylist, createPlaylist, failureText, useNewPlaylistDialog } from '../actions'
import type { Song } from '../api/models'
import type { Privacy } from '../api/requests'
import { usePresence } from '../motion'
import { SegThumb } from './SegThumb'
import { trapFocus } from './trapFocus'
import './NewPlaylist.css'

export const VISIBILITY: { value: Privacy; label: string }[] = [
  { value: 'PRIVATE', label: 'Private' },
  { value: 'UNLISTED', label: 'Unlisted' },
  { value: 'PUBLIC', label: 'Public' },
]

export function NewPlaylistDialog() {
  const { shown, leaving, done } = usePresence(useNewPlaylistDialog())
  return shown ? <Dialog song={shown.song} leaving={leaving} done={done} /> : null
}

function Dialog({ song, leaving, done }: { song?: Song; leaving: boolean; done: () => void }) {
  const [title, setTitle] = useState('')
  const [privacy, setPrivacy] = useState<Privacy>('PRIVATE')
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string>()
  const titleField = useRef<HTMLInputElement>(null)
  useDialogFocus(closeNewPlaylist, titleField)

  const submit = async (event: FormEvent) => {
    event.preventDefault()
    if (!title.trim() || busy) return
    setBusy(true)
    setError(undefined)
    try {
      await createPlaylist(title.trim(), privacy, song)
      closeNewPlaylist()
    } catch (err) {
      setError(failureText('create the playlist', err))
      setBusy(false)
    }
  }

  return (
    <div
      className={leaving ? 'dialog-layer leaving' : 'dialog-layer'}
      onMouseDown={(e) => e.target === e.currentTarget && closeNewPlaylist()}
      onAnimationEnd={(e) => leaving && e.target === e.currentTarget && done()}
    >
      <form className="dialog" role="dialog" aria-modal="true" aria-labelledby="new-playlist-title" onSubmit={(e) => void submit(e)} onKeyDown={trapFocus}>
        <h2 id="new-playlist-title" className="dialog-title">
          New playlist
        </h2>
        <label className="dialog-field">
          Title
          <span className="field">
            <input ref={titleField} value={title} onChange={(e) => setTitle(e.target.value)} maxLength={150} />
          </span>
        </label>
        <VisibilityField id="new-playlist-visibility" value={privacy} onChange={setPrivacy} />
        {song && <p className="dialog-note">{song.title} will be its first song.</p>}
        {error && (
          <p className="dialog-error" role="alert">
            {error}
          </p>
        )}
        <div className="dialog-actions">
          <button type="button" className="btn" onClick={closeNewPlaylist}>
            Cancel
          </button>
          <button type="submit" className="btn primary" disabled={!title.trim() || busy}>
            {busy ? 'Creating…' : 'Create'}
          </button>
        </div>
      </form>
    </div>
  )
}

/**
 * Focuses `field`, closes the dialog on Escape, and gives focus back to whatever had it when the dialog opened.
 * It focuses the field itself rather than through autoFocus, which would move focus before the opener is read.
 */
export function useDialogFocus(close: () => void, field: RefObject<HTMLInputElement | null>) {
  const latest = useRef(close)
  useEffect(() => {
    latest.current = close
  })
  useEffect(() => {
    const opener = document.activeElement as HTMLElement | null
    field.current?.focus()
    const onKey = (e: globalThis.KeyboardEvent) => e.key === 'Escape' && latest.current()
    addEventListener('keydown', onKey)
    return () => {
      removeEventListener('keydown', onKey)
      opener?.focus()
    }
  }, [field])
}

export function VisibilityField({ id, value, onChange }: { id: string; value: Privacy; onChange: (value: Privacy) => void }) {
  const group = useRef<HTMLDivElement>(null)

  // Arrow keys move the choice, as in a native radio group; only the chosen option is a Tab stop.
  const onRadioKey = (event: KeyboardEvent) => {
    const step = event.key === 'ArrowRight' || event.key === 'ArrowDown' ? 1 : event.key === 'ArrowLeft' || event.key === 'ArrowUp' ? -1 : 0
    if (!step) return
    event.preventDefault()
    const at = VISIBILITY.findIndex((v) => v.value === value)
    const next = (at + step + VISIBILITY.length) % VISIBILITY.length
    onChange(VISIBILITY[next].value)
    group.current?.querySelectorAll<HTMLElement>('[role="radio"]')[next]?.focus()
  }

  return (
    <div className="dialog-field">
      <span id={id}>Visibility</span>
      <div ref={group} className="seg dialog-seg" role="radiogroup" aria-labelledby={id} onKeyDown={onRadioKey}>
        {VISIBILITY.map((v) => (
          <button key={v.value} type="button" role="radio" aria-checked={value === v.value} tabIndex={value === v.value ? 0 : -1} onClick={() => onChange(v.value)}>
            {v.label}
          </button>
        ))}
        <SegThumb />
      </div>
    </div>
  )
}
