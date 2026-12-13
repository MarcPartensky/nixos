import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { createRoot } from 'react-dom/client';

/* ---------- helpers ---------- */

function ago(ts) {
  if (!ts) return '';
  const s = Math.max(0, Math.floor(Date.now() / 1000 - ts));
  if (s < 45) return 'just now';
  const m = Math.floor(s / 60);
  if (m < 60) return `${m} min ago`;
  const h = Math.floor(m / 60);
  if (h < 24) return `${h} h ago`;
  const d = Math.floor(h / 24);
  if (d < 30) return `${d} d ago`;
  return new Date(ts * 1000).toLocaleDateString(undefined, { day: 'numeric', month: 'short', year: 'numeric' });
}

function size(bytes) {
  if (!Number.isFinite(bytes)) return '';
  const units = ['B', 'KB', 'MB', 'GB'];
  let i = 0;
  let n = bytes;
  while (n >= 1024 && i < units.length - 1) { n /= 1024; i += 1; }
  return `${n >= 100 || i === 0 ? Math.round(n) : n.toFixed(1)} ${units[i]}`;
}

function defaultName(file) {
  if (!file) return '';
  return /\.html?$/i.test(file.name) ? file.name.replace(/\.html?$/i, '') : file.name;
}

async function copyText(text) {
  try {
    await navigator.clipboard.writeText(text);
    return true;
  } catch (e) {
    // Clipboard API needs a secure context; fall back to a hidden textarea.
    try {
      const el = document.createElement('textarea');
      el.value = text;
      el.setAttribute('readonly', '');
      el.style.position = 'fixed';
      el.style.opacity = '0';
      document.body.appendChild(el);
      el.select();
      const ok = document.execCommand('copy');
      document.body.removeChild(el);
      return ok;
    } catch (err) {
      return false;
    }
  }
}

function uploadWithProgress(file, name, onProgress) {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    xhr.open('POST', '/upload');
    xhr.upload.addEventListener('progress', (e) => {
      if (e.lengthComputable) onProgress(e.loaded / e.total);
    });
    xhr.addEventListener('load', () => {
      let data = null;
      try { data = JSON.parse(xhr.responseText); } catch (e) { /* non-JSON error body */ }
      if (xhr.status === 200 && data && data.url) resolve(data);
      else reject(new Error((data && data.error) || `upload failed (HTTP ${xhr.status})`));
    });
    xhr.addEventListener('error', () => reject(new Error('network error')));
    xhr.addEventListener('abort', () => reject(new Error('upload cancelled')));
    const fd = new FormData();
    fd.append('file', file, file.name);
    fd.append('name', name);
    xhr.send(fd);
  });
}

/* ---------- icons ---------- */

const svg = (path, props) => (
  <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor"
       strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" {...props}>{path}</svg>
);

const IconUpload = (p) => svg(<><path d="M12 16V4" /><path d="m6 10 6-6 6 6" /><path d="M4 16v2a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-2" /></>, p);
const IconCopy = (p) => svg(<><rect x="9" y="9" width="11" height="11" rx="2" /><path d="M5 15V5a2 2 0 0 1 2-2h8" /></>, p);
const IconOpen = (p) => svg(<><path d="M14 4h6v6" /><path d="M20 4 10 14" /><path d="M18 14v4a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h4" /></>, p);
const IconEdit = (p) => svg(<><path d="M12 20h9" /><path d="M16.5 3.5a2.1 2.1 0 0 1 3 3L7 19l-4 1 1-4Z" /></>, p);
const IconTrash = (p) => svg(<><path d="M3 6h18" /><path d="M8 6V4h8v2" /><path d="M6 6l1 14h10l1-14" /></>, p);
const IconRefresh = (p) => svg(<><path d="M21 12a9 9 0 1 1-3-6.7" /><path d="M21 3v6h-6" /></>, p);
const IconSearch = (p) => svg(<><circle cx="11" cy="11" r="7" /><path d="m20 20-3.5-3.5" /></>, { width: 15, height: 15, ...p });
const IconCheck = (p) => svg(<><path d="m5 13 4 4L19 7" /></>, p);
const IconFile = (p) => svg(<><path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8Z" /><path d="M14 3v5h5" /></>, p);
const IconDrop = (p) => svg(<><path d="M12 3s-6 7-6 11a6 6 0 0 0 12 0c0-4-6-11-6-11Z" /><path d="M12 19v-6" /><path d="m9.5 15.5 2.5-2.5 2.5 2.5" /></>, p);

/* ---------- top bar ---------- */

function Header({ onRefresh, busy }) {
  return (
    <header className="header">
      <span className="mark"><IconDrop width={16} height={16} /></span>
      <span className="wordmark">drop<b>lify</b></span>
      <div className="header-right">
        <button
          type="button"
          className={`icon-btn${busy ? ' spin' : ''}`}
          onClick={onRefresh}
          title="Refresh"
          aria-label="Refresh the list"
        >
          <IconRefresh width={16} height={16} />
        </button>
      </div>
    </header>
  );
}

/* ---------- composer ---------- */

function Composer({ onPublished, notify }) {
  const [file, setFile] = useState(null);
  const [name, setName] = useState('');
  const [pct, setPct] = useState(null);
  const [dragOver, setDragOver] = useState(false);
  const [result, setResult] = useState(null);
  const inputRef = useRef(null);
  const nameRef = useRef(null);

  const pick = useCallback((f) => {
    if (!f) return;
    setFile(f);
    setName(defaultName(f));
    setResult(null);
    setPct(null);
  }, []);

  // Whole-window drag & drop, plus a paste handler: dropping anywhere works.
  useEffect(() => {
    let depth = 0;
    const isFileDrag = (e) => Array.from(e.dataTransfer?.types || []).includes('Files');
    const onEnter = (e) => { if (!isFileDrag(e)) return; depth += 1; setDragOver(true); };
    const onLeave = (e) => { if (!isFileDrag(e)) return; depth = Math.max(0, depth - 1); if (!depth) setDragOver(false); };
    const onOver = (e) => { if (isFileDrag(e)) e.preventDefault(); };
    const onDrop = (e) => {
      if (!isFileDrag(e)) return;
      e.preventDefault();
      depth = 0;
      setDragOver(false);
      pick(e.dataTransfer.files[0]);
    };
    const onPaste = (e) => {
      const f = e.clipboardData?.files?.[0];
      if (f) pick(f);
    };
    window.addEventListener('dragenter', onEnter);
    window.addEventListener('dragleave', onLeave);
    window.addEventListener('dragover', onOver);
    window.addEventListener('drop', onDrop);
    window.addEventListener('paste', onPaste);
    return () => {
      window.removeEventListener('dragenter', onEnter);
      window.removeEventListener('dragleave', onLeave);
      window.removeEventListener('dragover', onOver);
      window.removeEventListener('drop', onDrop);
      window.removeEventListener('paste', onPaste);
    };
  }, [pick]);

  const publish = useCallback(async (e) => {
    e?.preventDefault();
    if (!file || pct !== null) return;
    setPct(0);
    try {
      const data = await uploadWithProgress(file, name.trim() || defaultName(file), setPct);
      setResult({ url: data.url, slug: data.slug });
      setFile(null);
      setName('');
      setPct(null);
      onPublished(data.slug);
      notify('Published', 'ok');
    } catch (err) {
      setPct(null);
      notify(err.message || 'upload failed', 'err');
    }
  }, [file, name, pct, onPublished, notify]);

  const cancel = useCallback(() => {
    setFile(null);
    setName('');
    setPct(null);
    if (inputRef.current) inputRef.current.value = '';
  }, []);

  const uploading = pct !== null;

  return (
    <div className="composer-col">
      <div className="lede">
        <h1>Drop a file, get a URL</h1>
        <p>Anything you send stays on my own server. No account, no expiry.</p>
      </div>

      {!file && (
        <button type="button" className={`dropzone${dragOver ? ' over' : ''}`} onClick={() => inputRef.current?.click()}>
          <span className="dz-icon"><IconUpload width={26} height={26} /></span>
          <span className="dz-title">Drop a file or tap to browse</span>
          <span className="dz-sub">HTML pages, images, PDFs, scripts</span>
          <span className="dz-hint">/upload &middot; you also get a copyable link</span>
        </button>
      )}

      <input
        ref={inputRef}
        type="file"
        className="sr-only"
        onChange={(e) => pick(e.target.files?.[0])}
        aria-label="Choose a file to publish"
      />

      {file && (
        <form className="card stage" onSubmit={publish}>
          <div className="picked">
            <IconFile width={18} height={18} />
            <span className="picked-name" title={file.name}>{file.name}</span>
            <span className="picked-size">{size(file.size)}</span>
          </div>

          <div className="field">
            <label htmlFor="drop-name">Title</label>
            <input
              id="drop-name"
              ref={nameRef}
              className="input"
              value={name}
              onChange={(e) => setName(e.target.value)}
              placeholder={defaultName(file) || 'Untitled'}
              maxLength={180}
              disabled={uploading}
              autoComplete="off"
            />
          </div>

          {uploading && (
            <div className="progress" role="progressbar" aria-valuemin="0" aria-valuemax="100"
                 aria-valuenow={Math.round(pct * 100)}>
              <i style={{ width: `${Math.round(pct * 100)}%` }} />
            </div>
          )}

          <div className="row">
            <button type="submit" className="btn btn-primary" disabled={uploading}>
              {uploading ? `${Math.round(pct * 100)}%` : 'Publish'}
            </button>
            <button type="button" className="btn btn-ghost" onClick={cancel} disabled={uploading}>Cancel</button>
          </div>
        </form>
      )}

      {result && (
        <div className="result">
          <div className="result-head"><IconCheck width={15} height={15} /> Hosted</div>
          <div className="result-url">{result.url}</div>
          <div className="row">
            <button
              type="button"
              className="btn btn-primary btn-small"
              onClick={async () => notify((await copyText(result.url)) ? 'Link copied' : 'Copy failed', 'ok')}
            >
              <IconCopy width={14} height={14} /> Copy link
            </button>
            <a className="btn btn-small" href={result.url} target="_blank" rel="noreferrer">
              <IconOpen width={14} height={14} /> Open
            </a>
          </div>
        </div>
      )}

      <div className="tips">
        <span><b>Drop</b> anywhere on the page, or paste a file</span>
        <span><b>Search</b> press / to filter the library</span>
        <span><b>Public</b> every drop is listed in the library below</span>
      </div>
    </div>
  );
}

/* ---------- one drop ---------- */

function Item({ f, fresh, onChanged, onRemoved, notify }) {
  const [editing, setEditing] = useState(false);
  const [draft, setDraft] = useState(f.name);
  const [confirming, setConfirming] = useState(false);
  const [busy, setBusy] = useState(false);
  const timer = useRef(null);

  useEffect(() => () => clearTimeout(timer.current), []);

  const startEdit = () => { setDraft(f.name); setEditing(true); };

  const saveName = async () => {
    const value = draft.trim();
    if (!value || value === f.name) { setEditing(false); return; }
    setBusy(true);
    try {
      const res = await fetch('/rename', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ slug: f.slug, name: value }),
      });
      const data = await res.json();
      if (!res.ok || !data.ok) throw new Error(data.error || 'rename failed');
      onChanged(f.slug, value);
      setEditing(false);
      notify('Renamed', 'ok');
    } catch (err) {
      notify(err.message, 'err');
    } finally {
      setBusy(false);
    }
  };

  const remove = async () => {
    if (!confirming) {
      setConfirming(true);
      timer.current = setTimeout(() => setConfirming(false), 3000);
      return;
    }
    clearTimeout(timer.current);
    setBusy(true);
    try {
      const res = await fetch('/delete', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ slug: f.slug }),
      });
      const data = await res.json();
      if (!res.ok || !data.ok) throw new Error(data.error || 'delete failed');
      onRemoved(f.slug);
      notify('Deleted', 'ok');
    } catch (err) {
      setBusy(false);
      setConfirming(false);
      notify(err.message, 'err');
    }
  };

  return (
    <li className={`item${fresh ? ' fresh' : ''}`} style={busy && !editing ? { opacity: 0.5 } : undefined}>
      <div className="item-top">
        <span className="item-name">{f.name || 'untitled'}</span>
      </div>

      <div className="item-meta">
        <span className="slug">/{f.slug}</span>
        <span className="dot" />
        <span>{ago(f.uploaded_at)}</span>
      </div>

      {editing ? (
        <div className="rename-row">
          <input
            className="input"
            value={draft}
            onChange={(e) => setDraft(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === 'Enter') { e.preventDefault(); saveName(); }
              if (e.key === 'Escape') setEditing(false);
            }}
            autoFocus
            maxLength={180}
            aria-label="New title"
          />
          <button type="button" className="btn btn-small btn-primary" onClick={saveName} disabled={busy}>Save</button>
          <button type="button" className="btn btn-small btn-ghost" onClick={() => setEditing(false)} disabled={busy}>Esc</button>
        </div>
      ) : (
        <div className="actions">
          <button
            type="button"
            className="btn btn-small"
            onClick={async () => notify((await copyText(f.url)) ? 'Link copied' : 'Copy failed', 'ok')}
          >
            <IconCopy width={14} height={14} /> Copy
          </button>
          <a className="btn btn-small" href={f.url} target="_blank" rel="noreferrer">
            <IconOpen width={14} height={14} /> Open
          </a>
          <button type="button" className="btn btn-small" onClick={startEdit} disabled={busy}>
            <IconEdit width={14} height={14} /> Rename
          </button>
          <button
            type="button"
            className={`btn btn-small btn-danger${confirming ? ' confirming' : ''}`}
            onClick={remove}
            disabled={busy}
          >
            <IconTrash width={14} height={14} /> {confirming ? 'Confirm' : 'Delete'}
          </button>
        </div>
      )}
    </li>
  );
}

/* ---------- app ---------- */

function App() {
  const [files, setFiles] = useState(null);
  const [query, setQuery] = useState('');
  const [fresh, setFresh] = useState(null);
  const [busy, setBusy] = useState(false);
  const [toast, setToast] = useState(null);
  const searchRef = useRef(null);

  const notify = useCallback((msg, kind = 'ok') => setToast({ msg, kind, at: Date.now() }), []);

  useEffect(() => {
    if (!toast) return undefined;
    const t = setTimeout(() => setToast(null), 2600);
    return () => clearTimeout(t);
  }, [toast]);

  const load = useCallback(async () => {
    setBusy(true);
    try {
      const res = await fetch('/files', { cache: 'no-store' });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const data = await res.json();
      data.sort((a, b) => (b.uploaded_at || 0) - (a.uploaded_at || 0));
      setFiles(data);
    } catch (e) {
      setFiles((prev) => (prev === null ? [] : prev));
      notify('Could not load the list', 'err');
    } finally {
      setBusy(false);
    }
  }, [notify]);

  useEffect(() => { load(); }, [load]);

  // A phone coming back from another app should show what changed meanwhile.
  useEffect(() => {
    const onVisible = () => { if (document.visibilityState === 'visible') load(); };
    document.addEventListener('visibilitychange', onVisible);
    return () => document.removeEventListener('visibilitychange', onVisible);
  }, [load]);

  useEffect(() => {
    const onKey = (e) => {
      const tag = (e.target?.tagName || '').toLowerCase();
      if (e.key === '/' && tag !== 'input' && tag !== 'textarea') {
        e.preventDefault();
        searchRef.current?.focus();
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, []);

  const onPublished = useCallback((slug) => {
    setFresh(slug);
    load();
    setTimeout(() => setFresh(null), 2000);
  }, [load]);

  const onChanged = useCallback((slug, name) => {
    setFiles((prev) => (prev || []).map((f) => (f.slug === slug ? { ...f, name } : f)));
  }, []);

  const onRemoved = useCallback((slug) => {
    setFiles((prev) => (prev || []).filter((f) => f.slug !== slug));
  }, []);

  const shown = useMemo(() => {
    const list = files || [];
    const q = query.trim().toLowerCase();
    if (!q) return list;
    return list.filter((f) => `${f.name || ''} ${f.slug}`.toLowerCase().includes(q));
  }, [files, query]);

  return (
    <div className="app">
      <Header onRefresh={load} busy={busy} />
      <main className="main">
        <Composer onPublished={onPublished} notify={notify} />

        <section className="panel" aria-label="Published drops">
          <div className="panel-head">
            <span className="panel-title">Library</span>
            {files && <span className="count">{shown.length === files.length ? files.length : `${shown.length}/${files.length}`}</span>}
          </div>

          <div className="search-wrap">
            <IconSearch />
            <input
              ref={searchRef}
              className="search"
              type="search"
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              placeholder="Search by title or slug"
              aria-label="Search drops"
              autoComplete="off"
            />
          </div>

          {files === null ? (
            <ul className="list" aria-hidden="true">
              <li className="skel" /><li className="skel" /><li className="skel" />
            </ul>
          ) : shown.length === 0 ? (
            <div className="empty">
              {files.length === 0 ? 'Nothing here yet. Drop a file to start.' : `No drop matches “${query}”.`}
            </div>
          ) : (
            <ul className="list">
              {shown.map((f) => (
                <Item
                  key={f.slug}
                  f={f}
                  fresh={f.slug === fresh}
                  onChanged={onChanged}
                  onRemoved={onRemoved}
                  notify={notify}
                />
              ))}
            </ul>
          )}
        </section>
      </main>

      {toast && (
        <div className={`toast ${toast.kind === 'err' ? 'err' : 'ok'}`} role="status">
          {toast.kind === 'err' ? null : <IconCheck width={14} height={14} />}
          {toast.msg}
        </div>
      )}
    </div>
  );
}

createRoot(document.getElementById('root')).render(<App />);
