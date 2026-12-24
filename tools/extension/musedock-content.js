// Injected into every muse.ai page by the built-in readerview WebExtension
// (patched into the app bundle). Scrapes Muse's usage percent from DOM and
// Next.js server-action responses, then reports it to the native dylib's
// local control server through the background script.
(function () {
  if (!/(^|\.)muse\.ai$/i.test(location.hostname)) return;
  if (window.__museDockUsageProbe) return;
  window.__museDockUsageProbe = true;

  function send(v) {
    try {
      browser.runtime.sendMessage({ type: 'musedock-usage', percent: v });
    } catch (e) {}
  }

  function parsePercentUsed(t) {
    if (!t) return null;
    var m = t.match(/\\?"percentUsed\\?"\s*:\s*(\d+(?:\.\d+)?)/);
    if (!m) return null;
    var v = parseFloat(m[1]);
    return (v >= 0 && v <= 100) ? v : null;
  }

  function scanText(t) {
    if (!t) return false;
    var pv = parsePercentUsed(t);
    if (pv !== null) { send(pv); return true; }
    var patterns = [
      /(\d{1,3}(?:\.\d+)?)\s*%\s*(?:used|已使用|已用)/i,
      /(?:used|已使用|已用)[^%]{0,20}?(\d{1,3}(?:\.\d+)?)\s*%/i,
      /(?:额度|用量|使用量)[^%]{0,40}?(\d{1,3}(?:\.\d+)?)\s*%/
    ];
    for (var i = 0; i < patterns.length; i++) {
      var m = t.match(patterns[i]);
      if (m) {
        var v = parseFloat(m[1]);
        if (v >= 0 && v <= 100) { send(v); return true; }
      }
    }
    return false;
  }

  var lastInputAt = 0, editableFocused = false, refreshDeferred = false;
  function isEditable(el) {
    return !!el && (el.tagName === 'TEXTAREA' || el.tagName === 'INPUT' || el.isContentEditable);
  }
  document.addEventListener('input', function () { lastInputAt = Date.now(); }, true);
  document.addEventListener('focusin', function (e) { editableFocused = isEditable(e.target); }, true);
  document.addEventListener('focusout', function () { editableFocused = false; }, true);
  function isTyping() { return editableFocused || (Date.now() - lastInputAt < 3000); }

  function scanAll() {
    if (isTyping() || window.__musePaused) return;
    try { scanText(document.body ? document.body.innerText : ''); } catch (e) {}
  }

  function headerVal(headers, name) {
    if (!headers) return null;
    try { if (typeof headers.get === 'function') return headers.get(name); } catch (e) {}
    if (Array.isArray(headers)) {
      for (var i = 0; i < headers.length; i++) {
        if (headers[i] && String(headers[i][0]).toLowerCase() === name) return headers[i][1];
      }
      return null;
    }
    for (var k in headers) { if (k.toLowerCase() === name) return headers[k]; }
    return null;
  }

  var ofetch = window.fetch;
  if (ofetch) {
    window.fetch = function () {
      var input = arguments[0];
      var init = arguments[1] || {};
      var reqUrl = (input && input.url) ? input.url : input;
      var method = String(init.method || (input && input.method) || 'GET').toUpperCase();
      var action = headerVal(init.headers, 'next-action') ||
                   headerVal(input && input.headers, 'next-action');
      var bodyPromise;
      if (init.body != null) {
        bodyPromise = Promise.resolve(typeof init.body === 'string' ? init.body : null);
      } else if (input && typeof input.clone === 'function') {
        bodyPromise = input.clone().text().catch(function () { return null; });
      } else {
        bodyPromise = Promise.resolve(null);
      }
      var inspect = false;
      try {
        var u0 = new URL(reqUrl, location.href);
        inspect = u0.origin === location.origin &&
          ((method === 'POST' && u0.pathname === '/') ||
           /usage|subscription|quota|billing/i.test(u0.pathname));
      } catch (e) {}
      if (!inspect) return ofetch.apply(this, arguments);
      return ofetch.apply(this, arguments).then(function (resp) {
        try {
          var clen = parseInt(resp.headers.get('content-length') || '0', 10);
          if (clen > 600000) return resp;
          resp.clone().text().then(function (t) {
            if (!t || t.length >= 600000) return;
            var pv = parsePercentUsed(t);
            if (pv !== null) send(pv);
            try {
              var u = new URL(reqUrl, location.href);
              if (method === 'POST' && u.origin === location.origin &&
                  u.pathname === '/' && action && t.indexOf('percentUsed') >= 0) {
                bodyPromise.then(function (b) {
                  if (b != null) {
                    try {
                      localStorage.setItem('__museUsageAction', action);
                      localStorage.setItem('__museUsageBody', b);
                    } catch (e) {}
                  }
                });
              }
            } catch (e) {}
            if (pv === null) scanText(t);
          });
        } catch (e) {}
        return resp;
      });
    };
  }

  var lastRefresh = 0;
  window.__museRefreshUsage = function (force) {
    if (window.__musePaused) return;
    if (isTyping()) {
      if (!refreshDeferred) {
        refreshDeferred = true;
        setTimeout(function () {
          refreshDeferred = false;
          window.__museRefreshUsage(true);
        }, 30000);
      }
      return;
    }
    var now = Date.now();
    if (!force && now - lastRefresh < 15000) return;
    lastRefresh = now;
    if (!ofetch) return;
    var action = null, body = null;
    try {
      action = localStorage.getItem('__museUsageAction');
      body = localStorage.getItem('__museUsageBody');
    } catch (e) {}
    if (!action || body == null) { scanAll(); return; }
    ofetch('/', {
      method: 'POST',
      headers: { 'next-action': action, 'content-type': 'text/plain;charset=UTF-8' },
      credentials: 'include',
      body: body
    }).then(function (r) { return r.text(); })
      .then(function (t) {
        var pv = parsePercentUsed(t);
        if (pv !== null) { send(pv); return; }
        try {
          localStorage.removeItem('__museUsageAction');
          localStorage.removeItem('__museUsageBody');
        } catch (e) {}
      })
      .catch(function () {});
  };

  setInterval(function () { window.__museRefreshUsage(); }, 600000);
  setInterval(scanAll, 5000);
  document.addEventListener('DOMContentLoaded', scanAll);
  document.addEventListener('visibilitychange', function () {
    if (!document.hidden) window.__museRefreshUsage();
  });
  setTimeout(scanAll, 2000);
  setTimeout(function () { window.__museRefreshUsage(); }, 3500);
})();

// Navigation shortcuts: poll the native dylib for commands queued by the
// two-finger gestures (reload / forward / back). Runs on every page, not only
// muse.ai, so refresh/forward works on login pages too.
(function () {
  if (window.__museDockCommandPoll) return;
  window.__museDockCommandPoll = true;
  var busy = false;
  function run(action) {
    if (action === 'reload') {
      try { location.reload(); } catch (e) {}
    } else if (action === 'forward') {
      try { history.forward(); } catch (e) {}
    } else if (action === 'back') {
      try { history.back(); } catch (e) {}
    }
  }
  function poll() {
    if (busy || document.visibilityState === 'hidden') return;
    try {
      if (!browser || !browser.runtime || !browser.runtime.sendMessage) return;
    } catch (e) { return; }
    busy = true;
    var p = browser.runtime.sendMessage({ type: 'musedock-poll' });
    if (!p || typeof p.then !== 'function') { busy = false; return; }
    p.then(function (res) {
      busy = false;
      if (res && res.action) run(res.action);
    }, function () { busy = false; });
  }
  setInterval(poll, 500);
  poll();
})();
