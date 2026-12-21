// Shared helpers for the counter page and the dashboard.
(function () {
  const CFG = window.PITP_CONFIG;

  // localStorage wrapper that never throws (private modes, full storage).
  const LS = {
    get(k, d) {
      try {
        const v = localStorage.getItem('pitp.' + k);
        return v === null ? d : JSON.parse(v);
      } catch (e) { return d; }
    },
    set(k, v) { try { localStorage.setItem('pitp.' + k, JSON.stringify(v)); } catch (e) { /* ignore */ } },
    del(k) { try { localStorage.removeItem('pitp.' + k); } catch (e) { /* ignore */ } },
  };

  function uuid() {
    if (window.crypto && crypto.randomUUID) return crypto.randomUUID();
    const b = crypto.getRandomValues(new Uint8Array(16));
    b[6] = (b[6] & 15) | 64;
    b[8] = (b[8] & 63) | 128;
    const h = Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('');
    return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
  }

  // An error the server answered with (wrong PIN, unknown shift...), as opposed to no connection.
  class ApiError extends Error {
    constructor(message, status) { super(message); this.status = status; }
  }

  // Call one of the pitp_* database functions.
  async function rpc(fn, args, timeoutMs = 10000) {
    const ctl = new AbortController();
    const timer = setTimeout(() => ctl.abort(), timeoutMs);
    let r;
    try {
      r = await fetch(`${CFG.url}/rest/v1/rpc/${fn}`, {
        method: 'POST',
        headers: { apikey: CFG.key, 'Content-Type': 'application/json' },
        body: JSON.stringify(args),
        signal: ctl.signal,
        cache: 'no-store',
      });
    } finally {
      clearTimeout(timer);
    }
    if (!r.ok) {
      let msg = '';
      try { msg = (await r.json()).message || ''; } catch (e) { /* not JSON */ }
      throw new ApiError(msg || `HTTP ${r.status}`, r.status);
    }
    return r.json();
  }

  function fmtTime(iso) {
    return new Date(iso).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
  }

  function esc(s) {
    return String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  }

  window.PITP = { LS, uuid, rpc, ApiError, fmtTime, esc };
})();
