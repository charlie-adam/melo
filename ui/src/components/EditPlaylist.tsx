import { useRef, useState, type FormEvent } from 'react'
import { editPlaylist, failureText } from '../actions'
import type { PlaylistDetails } from '../api/models'
import { usePresence } from '../motion'
import { useDialogFocus, VisibilityField } from './NewPlaylist'
import { trapFocus } from './trapFocus'
import './NewPlaylist.css'

/** The edit dialog for a playlist you own. `details` is what the playlist has now; undefined closes the dialog. */
export function EditPlaylistDialog({ playlistId, details, close }: { playlistId: string; details?: PlaylistDetails; close: () => void }) {
  const { shown, leaving, done } = usePresence(details)
  return shown ? <Dialog playlistId={playlistId} before={shown} leaving={leaving} done={done} close={close} /> : null
}

function Dialog({ playlistId, before, leaving, done, close }: { playlistId: string; before: PlaylistDetails; leaving: boolean; done: () => void; close: () => void }) {
  const [title, setTitle] = useState(before.title)
  const [description, setDescription] = useState(before.description)
  const [privacy, setPrivacy] = useState(before.privacy)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string>()
  const titleField = useRef<HTMLInputElement>(null)
  useDialogFocus(close, titleField)

  const after: PlaylistDetails = { title: title.trim(), description: description.trim(), privacy }
  const changed = after.title !== before.title || after.description !== before.description || after.privacy !== before.privacy

  const submit = async (event: FormEvent) => {
    event.preventDefault()
    if (!after.title || !changed || busy) return
    setBusy(true)
    setError(undefined)
    try {
      await editPlaylist(playlistId, before, after)
      close()
    } catch (err) {
      setError(failureText('save the playlist', err))
      setBusy(false)
    }
  }

  return (
    <div
      className={leaving ? 'dialog-layer leaving' : 'dialog-layer'}
      onMouseDown={(e) => e.target === e.currentTarget && close()}
      onAnimationEnd={(e) => leaving && e.target === e.currentTarget && done()}
    >
      <form className="dialog" role="dialog" aria-modal="true" aria-labelledby="edit-playlist-title" onSubmit={(e) => void submit(e)} onKeyDown={trapFocus}>
        <h2 id="edit-playlist-title" className="dialog-title">
          Edit playlist
        </h2>
        <label className="dialog-field">
          Title
          <span className="field">
            <input ref={titleField} value={title} onChange={(e) => setTitle(e.target.value)} maxLength={150} />
          </span>
        </label>
        <label className="dialog-field">
          Description
          <span className="field area">
            <textarea value={description} onChange={(e) => setDescription(e.target.value)} maxLength={5000} rows={4} />
          </span>
        </label>
        <VisibilityField id="edit-playlist-visibility" value={privacy} onChange={setPrivacy} />
        {error && (
          <p className="dialog-error" role="alert">
            {error}
          </p>
        )}
        <div className="dialog-actions">
          <button type="button" className="btn" onClick={close}>
            Cancel
          </button>
          <button type="submit" className="btn primary" disabled={!after.title || !changed || busy}>
            {busy ? 'Saving…' : 'Save'}
          </button>
        </div>
      </form>
    </div>
  )
}
