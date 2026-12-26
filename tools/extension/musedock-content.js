// Injected into every muse.ai page by the built-in readerview WebExtension
// (patched into the app bundle at document_start). Quota/profile capture runs
// in the PAGE world (injected via the page CSP nonce) so the fetch hook keeps
// Muse's same-origin principal; the content script only relays results to the
// native dylib's local control server.
(function () {
  if (!/(^|\.)muse\.ai$/i.test(location.hostname)) return;
  if (window.__museDockUsageProbe) return;
  window.__museDockUsageProbe = true;
  try {
    var diagStart = browser.runtime.sendMessage({ type: 'musedock-diag', msg: 'content start ' + location.hostname });
    if (diagStart && diagStart.catch) diagStart.catch(function () {});
  } catch (e) {}

  var lastSentValue = -1, lastSentAt = 0;
  function send(v) {
    v = Number(v);
    if (!isFinite(v) || v < 0 || v > 100) return;
    var now = Date.now();
    if (v === lastSentValue && now - lastSentAt < 5000) return;
    lastSentValue = v;
    lastSentAt = now;
    try {
      var p = browser.runtime.sendMessage({ type: 'musedock-usage', percent: v });
      if (p && p.catch) p.catch(function () {});
    } catch (e) {}
  }

  function unescapeProfileStr(s) {
    s = String(s);
    for (var pass = 0; pass < 3; pass++) {
      var next = s.replace(/\\(["\\\/])/g, '$1')
                  .replace(/\\u0026/gi, '&')
                  .replace(/\\u002F/gi, '/')
                  .replace(/\\u003D/gi, '=');
      if (next === s) break;
      s = next;
    }
    return s;
  }

  function resolveProfileAvatar(u) {
    if (!u) return '';
    u = unescapeProfileStr(u).replace(/&amp;/g, '&');
    if (u.indexOf('//') === 0) return 'https:' + u;
    if (u.charAt(0) === '/') return 'https://muse.ai' + u;
    if (/^https?:\/\//i.test(u)) return u;
    return '';
  }

  function pickAvatar(o) {
    if (!o || typeof o !== 'object') return '';
    var keys = ['profile_picture_url', 'profilePictureUrl', 'profile_pic_url', 'profilePicUrl',
                'avatar_url', 'avatarUrl', 'avatar', 'picture_url'];
    for (var i = 0; i < keys.length; i++) {
      var v = o[keys[i]];
      if (typeof v === 'string' && v.length > 0) return resolveProfileAvatar(v);
    }
    return '';
  }

  function pickName(o) {
    if (!o || typeof o !== 'object') return '';
    var keys = ['name', 'display_name', 'displayName', 'muse_name', 'title'];
    for (var i = 0; i < keys.length; i++) {
      var v = o[keys[i]];
      if (typeof v === 'string' && v.trim().length > 0) return unescapeProfileStr(v.trim());
    }
    return '';
  }

  function findMuseProfileObject(obj, depth) {
    if (!obj || typeof obj !== 'object' || depth > 8) return null;
    var mp = null;
    try { mp = obj.muse_profile || obj.museProfile; } catch (e) {}
    if (mp) {
      if (typeof mp === 'string') {
        try { mp = JSON.parse(mp); } catch (e) { mp = null; }
      }
      if (mp && typeof mp === 'object') {
        var nm = pickName(mp), av = pickAvatar(mp);
        if (nm || av) return { name: nm, avatar: av };
      }
    }
    if (depth < 4) {
      try {
        if (typeof obj.profile_picture_url === 'string' || typeof obj.profilePictureUrl === 'string') {
          var directName = pickName(obj);
          var directAvatar = pickAvatar(obj);
          if (directName && directAvatar) return { name: directName, avatar: directAvatar };
        }
      } catch (e) {}
    }
    var keys = null;
    try { keys = Object.keys(obj); } catch (e) { return null; }
    for (var i = 0; i < keys.length && i < 120; i++) {
      var v = null;
      try { v = obj[keys[i]]; } catch (e) { continue; }
      if (v && typeof v === 'object') {
        var r = findMuseProfileObject(v, depth + 1);
        if (r) return r;
      }
    }
    return null;
  }

  function profileFromText(t) {
    if (!t || typeof t !== 'string' || t.length > 500000) return null;
    if (t.indexOf('muse_profile') < 0 && t.indexOf('museProfile') < 0 &&
        t.indexOf('profile_picture_url') < 0 && t.indexOf('profilePictureUrl') < 0) {
      return null;
    }
    try {
      var p = findMuseProfileObject(JSON.parse(t), 0);
      if (p && (p.name || p.avatar)) return p;
    } catch (e) {}
    var idx = t.indexOf('muse_profile');
    if (idx < 0) idx = t.indexOf('museProfile');
    if (idx < 0) idx = t.indexOf('profile_picture_url');
    if (idx < 0) idx = t.indexOf('profilePictureUrl');
    if (idx < 0) return null;
    var start = Math.max(0, idx - 200);
    var seg = t.slice(start, Math.min(t.length, idx + 2200));
    var nm = seg.match(/\\?"(?:name|display_name|displayName)\\?"\s*:\s*\\?"((?:\\.|[^"\\])*?)\\?"/);
    var av = seg.match(/\\?"(?:profile_picture_url|profilePictureUrl|profile_pic_url|avatar_url|avatar)\\?"\s*:\s*\\?"((?:\\.|[^"\\])*?)\\?"/);
    if (nm || av) {
      var out = {};
      if (nm) out.name = unescapeProfileStr(nm[1]).trim();
      if (av) out.avatar = resolveProfileAvatar(av[1]);
      if (out.name || out.avatar) return out;
    }
    return null;
  }

  var lastProfileSig = '';
  function reportProfile(p) {
    if (!p) return;
    var name = p.name || '';
    var avatar = p.avatar || '';
    if (!name && !avatar) return;
    var sig = name + '|' + avatar;
    if (sig === lastProfileSig) return;
    lastProfileSig = sig;
    try {
      var pr = browser.runtime.sendMessage({ type: 'musedock-profile', name: name, avatar: avatar });
      if (pr && pr.catch) pr.catch(function () {});
    } catch (e) {}
  }

  function parsePercentUsed(t) {
    if (!t || typeof t !== 'string') return null;
    if (t.indexOf('percentUsed') < 0 && t.indexOf('percent_used') < 0 &&
        t.indexOf('usagePercent') < 0 && t.indexOf('usedPercent') < 0 &&
        t.indexOf('usage_percent') < 0 && t.indexOf('weeklyPercentUsed') < 0 &&
        t.indexOf('weekly_percent_used') < 0) {
      return null;
    }
    var re = /(?:\\?["'])?(?:percentUsed|percent_used|usagePercent|usedPercent|usage_percent|weeklyPercentUsed|weekly_percent_used)(?:\\?["'])?\s*[:=]\s*(?:\\?["'])?(\d{1,3}(?:\.\d+)?)/i;
    var m = t.match(re);
    if (!m) return null;
    var v = parseFloat(m[1]);
    return (isFinite(v) && v >= 0 && v <= 100) ? v : null;
  }

  function scanText(t) {
    if (!t || typeof t !== 'string') return false;
    var pv = parsePercentUsed(t);
    if (pv !== null) { send(pv); return true; }
    var patterns = [
      /(\d{1,3}(?:\.\d+)?)\s*%\s*(?:used|已使用|已用|of\s+(?:weekly\s+)?quota)/i,
      /(?:used|已使用|已用|usage|quota)[^%\d]{0,24}?(\d{1,3}(?:\.\d+)?)\s*%/i,
      /(?:额度|用量|使用量|剩余额度)[^%\d]{0,40}?(\d{1,3}(?:\.\d+)?)\s*%/,
      /(\d{1,3}(?:\.\d+)?)\s*%[^%]{0,12}(?:额度|用量|剩余)/
    ];
    for (var i = 0; i < patterns.length; i++) {
      var m = t.match(patterns[i]);
      if (m) {
        var v = parseFloat(m[1]);
        if (isFinite(v) && v >= 0 && v <= 100) { send(v); return true; }
      }
    }
    return false;
  }

  // Events dispatched by the page-world probe (string/number details only so
  // they cross Gecko's Xray boundary cleanly).
  window.addEventListener('__musedock_quota', function (ev) {
    try { send(ev.detail); } catch (e) {}
  });
  window.addEventListener('__musedock_profile', function (ev) {
    try {
      var p = profileFromText(String(ev.detail || ''));
      if (p) reportProfile(p);
    } catch (e) {}
  });
  window.addEventListener('__musedock_diag', function (ev) {
    try {
      var dm = String(ev.detail || '').slice(0, 240);
      if (dm) {
        var dp = browser.runtime.sendMessage({ type: 'musedock-diag', msg: dm });
        if (dp && dp.catch) dp.catch(function () {});
      }
    } catch (e) {}
  });
  window.addEventListener('__musedock_action', function (ev) {
    try {
      var d = JSON.parse(String(ev.detail || '{}'));
      if (d && d.action) {
        var pr = browser.runtime.sendMessage({ type: 'musedock-usage-action', action: d.action, body: d.body || '' });
        if (pr && pr.catch) pr.catch(function () {});
      }
    } catch (e) {}
  });

  // Page-world probe source. Runs in the real page context (injected as an
  // inline script carrying Muse's CSP nonce), so wrapping window.fetch does NOT
  // change request origin/principal and cannot trigger the old login 403.
  function pageProbeMain() {
    if (window.__museDockPageProbe) return;
    window.__museDockPageProbe = true;
    var ACT = '__museUsageAction';
    var BODY = '__museUsageBody';
    var SEED = '__museSeedAction';
    var origFetch = window.fetch ? window.fetch.bind(window) : null;
    var profileKeys = /muse_profile|museProfile|profile_picture_url|profilePictureUrl/;

    function fire(name, detail) {
      try { window.dispatchEvent(new CustomEvent(name, { detail: detail })); } catch (e) {}
    }
    function diag(msg) {
      fire('__musedock_diag', String(msg || '').slice(0, 240));
    }
    function parsePercentUsed(t) {
      if (!t || typeof t !== 'string') return null;
      if (t.indexOf('percentUsed') < 0 && t.indexOf('percent_used') < 0 &&
          t.indexOf('usagePercent') < 0 && t.indexOf('usedPercent') < 0 &&
          t.indexOf('usage_percent') < 0 && t.indexOf('weeklyPercentUsed') < 0 &&
          t.indexOf('weekly_percent_used') < 0) {
        return null;
      }
      var re = /(?:\\?["'])?(?:percentUsed|percent_used|usagePercent|usedPercent|usage_percent|weeklyPercentUsed|weekly_percent_used)(?:\\?["'])?\s*[:=]\s*(?:\\?["'])?(\d{1,3}(?:\.\d+)?)/i;
      var m = t.match(re);
      if (!m) return null;
      var v = parseFloat(m[1]);
      return (isFinite(v) && v >= 0 && v <= 100) ? v : null;
    }
    function sendQuota(t) {
      var pv = parsePercentUsed(t);
      if (pv !== null) { fire('__musedock_quota', pv); return true; }
      var pats = [
        /(\d{1,3}(?:\.\d+)?)\s*%\s*(?:used|已使用|已用|of\s+(?:weekly\s+)?quota)/i,
        /(?:used|已使用|已用|usage|quota)[^%\d]{0,24}?(\d{1,3}(?:\.\d+)?)\s*%/i,
        /(?:额度|用量|使用量|剩余额度)[^%\d]{0,40}?(\d{1,3}(?:\.\d+)?)\s*%/,
        /(\d{1,3}(?:\.\d+)?)\s*%[^%]{0,12}(?:额度|用量|剩余)/
      ];
      for (var i = 0; i < pats.length; i++) {
        var m = t.match(pats[i]);
        if (m) {
          var v = parseFloat(m[1]);
          if (isFinite(v) && v >= 0 && v <= 100) { fire('__musedock_quota', v); return true; }
        }
      }
      return false;
    }
    function sendProfileText(t) {
      if (!t || t.length > 400000 || !profileKeys.test(t)) return;
      fire('__musedock_profile', t);
    }
    function headerVal(headers, name) {
      if (!headers) return null;
      try { if (typeof headers.get === 'function') return headers.get(name); } catch (e) {}
      try {
        if (Array.isArray(headers)) {
          for (var i = 0; i < headers.length; i++) {
            if (headers[i] && String(headers[i][0]).toLowerCase() === name) return headers[i][1];
          }
          return null;
        }
        for (var k in headers) {
          if (String(k).toLowerCase() === name) return headers[k];
        }
      } catch (e) {}
      return null;
    }
    var DISCOVERY_BODY = '[{"includeAgreement":true}]';
    var lastNotifiedAction = null, lastNotifiedBody = null;
    function setStoredAction(action, body) {
      if (!action || body == null || body.length > 4000) return false;
      try {
        localStorage.setItem(ACT, action);
        localStorage.setItem(BODY, body);
        return true;
      } catch (e) { return false; }
    }
    function notifyAction(action, body) {
      if (!action || body == null) return;
      if (action === lastNotifiedAction && body === lastNotifiedBody) return;
      lastNotifiedAction = action;
      lastNotifiedBody = body;
      fire('__musedock_action', JSON.stringify({ action: action, body: body }));
    }
    function saveAction(action, body) {
      if (!setStoredAction(action, body)) return;
      diag('learned action ' + String(action).slice(0, 8) + ' body=' + String(body).length);
      notifyAction(action, body);
    }
    function clearAction() {
      try { localStorage.removeItem(ACT); localStorage.removeItem(BODY); } catch (e) {}
    }
    function readAction() {
      var action = null, body = null;
      try { action = localStorage.getItem(ACT); body = localStorage.getItem(BODY); } catch (e) {}
      if (!action || body == null) {
        try {
          var seed = localStorage.getItem(SEED);
          if (seed) {
            var d = JSON.parse(seed);
            if (d && d.action && d.body != null) { action = d.action; body = d.body; }
          }
        } catch (e) {}
      }
      return (action && body != null) ? { action: action, body: body } : null;
    }
    window.addEventListener('__musedock_seed_action', function (ev) {
      try {
        var d = JSON.parse(String(ev.detail || '{}'));
        if (d && d.action && d.body != null) {
          setStoredAction(d.action, d.body);
          setTimeout(function () { refreshUsage(true); }, 300);
        }
      } catch (e) {}
    });

    // Same-origin server-action discovery, ported from CodexBar's museai plugin:
    // fetch the signed-in page, find the lazy settings module in its chunks,
    // then read fetchSubscriptionAction's action ID from the settings chunk.
    // All chunk fetches use force-cache so already-loaded page chunks are not
    // downloaded again over the proxy.
    function looksSignedInPage() {
      try {
        if (/login|signin|sign-in|auth|oidc/i.test(String(location.pathname || ''))) return false;
        if (document.querySelector('input[type="password"],input[name="phone"],input[type="tel"],input[name="username"]')) return false;
      } catch (e) {}
      return true;
    }
    function chunkPathsFromText(text) {
      var out = [], seen = {}, re = /(?:\/_next)?\/?static\/[A-Za-z0-9_~.\/-]+\.js/g;
      var m;
      while ((m = re.exec(text))) {
        var s = m[0];
        if (s.indexOf('/_next/') === 0) {}
        else if (s.indexOf('/static/') === 0) s = '/_next' + s;
        else if (s.indexOf('static/') === 0) s = '/_next/' + s;
        else continue;
        if (!/^\/_next\/static\/[A-Za-z0-9_~.\/-]+\.js$/.test(s)) continue;
        if (!seen[s]) { seen[s] = 1; out.push(s); }
      }
      return out;
    }
    function findSettingsModule(text) {
      var m, re = /\.A\((\d+)\)\.then\(\(\{([^}]*)\}/g;
      while ((m = re.exec(text))) {
        if (/Settings/.test(m[2])) return m[1];
      }
      var re2 = /\.A\((\d+)\)\.then\(\(([\s\S]{0,240})/g;
      while ((m = re2.exec(text))) {
        if (/Settings/.test(m[2])) return m[1];
      }
      return null;
    }
    function findLoaderPaths(text, module) {
      try {
        var re = new RegExp('[,{\\[]' + module + ',\\w+=>\\{\\w+\\.v\\(\\w+=>Promise\\.all\\(\\[([^\\]]*)');
        var m = re.exec(text);
        if (m) {
          var ps = chunkPathsFromText(m[1]);
          if (ps.length) return ps;
        }
      } catch (e) {}
      var idx = 0;
      while ((idx = text.indexOf(module, idx)) >= 0) {
        var seg = text.slice(idx, idx + 900);
        var m2 = seg.match(/Promise\.all\(\[([^\]]*)\]/);
        if (m2) {
          var p2 = chunkPathsFromText(m2[1]);
          if (p2.length) return p2;
        }
        idx += module.length;
      }
      return [];
    }
    function findActionIdInText(text) {
      var m = /"([0-9a-f]{40,})",[^"]{0,200}"fetchSubscriptionAction"/.exec(text);
      if (m) return m[1];
      var pos = text.indexOf('fetchSubscriptionAction');
      if (pos >= 0) {
        var before = text.slice(Math.max(0, pos - 900), pos + 80);
        var re = /"([0-9a-f]{20,})"/g, mm, last = null;
        while ((mm = re.exec(before))) last = mm[1];
        if (last) return last;
      }
      return null;
    }
    function fetchChunkText(path) {
      try {
        return origFetch(path, {
          credentials: 'omit',
          cache: 'force-cache',
          headers: { Accept: '*/*' }
        }).then(function (r) {
          return r && r.ok ? r.text() : '';
        }, function () { return ''; });
      } catch (e) { return Promise.resolve(''); }
    }
    function fetchChunkBatch(paths) {
      var tasks = [];
      for (var i = 0; i < paths.length; i++) tasks.push(fetchChunkText(paths[i]));
      return Promise.all(tasks);
    }
    var discoveryRunning = null;
    var lastDiscoveryAt = 0;
    function discoverUsageAction(force) {
      if (!origFetch) return Promise.resolve(null);
      if (discoveryRunning) return discoveryRunning;
      var now = Date.now();
      if (!force && now - lastDiscoveryAt < 300000) return Promise.resolve(null);
      if (!looksSignedInPage()) return Promise.resolve(null);
      lastDiscoveryAt = now;
      discoveryRunning = origFetch('/', {
        credentials: 'include',
        headers: { Accept: 'text/html' },
        cache: 'no-store'
      }).then(function (r) {
        return r && r.ok ? r.text() : '';
      }, function () { return ''; }).then(function (html) {
        if (!html) return null;
        var paths = chunkPathsFromText(html).slice(0, 96);
        if (!paths.length) return null;
        var combined = '';
        function fetchSettings(actionPaths) {
          var found = null;
          function next(j) {
            if (found || j >= actionPaths.length) return Promise.resolve(found);
            return fetchChunkBatch(actionPaths.slice(j, j + 8)).then(function (bodies) {
              for (var i = 0; i < bodies.length; i++) {
                var id = findActionIdInText(bodies[i] || '');
                if (id) { found = id; break; }
              }
              return found || next(j + 8);
            });
          }
          return next(0);
        }
        function nextPageBatch(i) {
          if (i >= paths.length) return Promise.resolve(null);
          return fetchChunkBatch(paths.slice(i, i + 8)).then(function (bodies) {
            combined += '\n' + bodies.join('\n');
            if (combined.length > 8 * 1024 * 1024) return null;
            var module = findSettingsModule(combined);
            if (module) {
              var loaderPaths = findLoaderPaths(combined, module);
              if (loaderPaths.length) return fetchSettings(loaderPaths.slice(0, 32));
            }
            return nextPageBatch(i + 8);
          });
        }
        return nextPageBatch(0);
      }).then(function (actionId) {
        discoveryRunning = null;
        if (!actionId) {
          diag('discover fail');
          return null;
        }
        diag('discover ok ' + String(actionId).slice(0, 8));
        setStoredAction(actionId, DISCOVERY_BODY);
        return { action: actionId, body: DISCOVERY_BODY };
      }, function () {
        discoveryRunning = null;
        diag('discover error');
        return null;
      });
      return discoveryRunning;
    }

    var refreshing = false;
    var lastRefreshAt = 0;
    function postUsageAction(action, body) {
      try {
        return origFetch('/', {
          method: 'POST',
          headers: {
            'Next-Action': action,
            'Accept': 'text/x-component',
            'Content-Type': 'text/plain;charset=UTF-8'
          },
          credentials: 'include',
          body: body
        }).then(function (r) {
          if (!r) return { status: 0, ok: false, text: '' };
          var status = r.status, ok = r.ok;
          return r.text().then(function (t) {
            return { status: status, ok: ok, text: t || '' };
          }, function () { return { status: status, ok: ok, text: '' }; });
        }, function () { return { status: 0, ok: false, text: '' }; });
      } catch (e) { return Promise.resolve({ status: 0, ok: false, text: '' }); }
    }
    function performUsageRefresh(action, body) {
      if (refreshing || !action) return;
      refreshing = true;
      postUsageAction(action, body).then(function (res) {
        if (!res || !res.ok) {
          diag('refresh status=' + (res ? res.status : 0));
          if (res && (res.status === 400 || res.status === 401 || res.status === 403 || res.status === 404)) {
            clearAction();
            if (res.status === 404) lastDiscoveryAt = 0;
          }
          return;
        }
        var t = res.text;
        if (!t) return;
        var foundQuota = sendQuota(t);
        sendProfileText(t);
        diag('refresh ok quota=' + (foundQuota ? '1' : '0'));
        if (foundQuota) {
          notifyAction(action, body);
        } else if (!/percentUsed|percent_used|usagePercent|usedPercent/i.test(t)) {
          clearAction();
        }
      }).catch(function () {}).then(function () { refreshing = false; });
    }
    function refreshUsage(force) {
      if (window.__musePaused || refreshing || !origFetch) return;
      var saved = readAction();
      if (!saved) {
        scanAll();
        if (discoveryRunning) return;
        discoverUsageAction(force).then(function (found) {
          if (!found || !found.action) return;
          if (refreshing) return;
          lastRefreshAt = Date.now();
          performUsageRefresh(found.action, found.body);
        });
        return;
      }
      var now = Date.now();
      if (!force && now - lastRefreshAt < 15000) return;
      lastRefreshAt = now;
      performUsageRefresh(saved.action, saved.body);
    }

    window.__museRefreshUsage = function (force) { refreshUsage(force); };

    function scanAll() {
      try {
        var bodyText = document.body ? document.body.innerText : '';
        if (bodyText) sendQuota(bodyText);
      } catch (e) {}
      try {
        var scripts = document.scripts || [];
        for (var i = 0; i < scripts.length && i < 120; i++) {
          var t = scripts[i] && scripts[i].textContent;
          if (!t || t.length > 1500000) continue;
          if (t.indexOf('percentUsed') >= 0 || t.indexOf('percent_used') >= 0 ||
              t.indexOf('usagePercent') >= 0 || t.indexOf('usedPercent') >= 0) {
            sendQuota(t);
          }
          if (profileKeys.test(t)) sendProfileText(t);
        }
      } catch (e) {}
    }
    setInterval(function () { if (!window.__musePaused) scanAll(); }, 8000);
    setInterval(function () { refreshUsage(false); }, 60000);
    try {
      document.addEventListener('visibilitychange', function () {
        if (!document.hidden) { scanAll(); refreshUsage(false); }
      });
    } catch (e) {}
    try {
      document.addEventListener('DOMContentLoaded', function () {
        scanAll();
        setTimeout(function () { refreshUsage(true); }, 2500);
      });
    } catch (e) {}

    if (origFetch) {
      window.fetch = function (input, init) {
        var args = arguments;
        var reqUrl = (input && input.url) ? input.url : input;
        var method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();
        var action = null;
        try {
          action = headerVal(init && init.headers, 'next-action') ||
                   headerVal(input && input.headers, 'next-action');
        } catch (e) {}
        var bodyPromise = null;
        try {
          if (init && init.body != null) {
            var b = init.body;
            if (typeof b === 'string') bodyPromise = Promise.resolve(b);
            else if (b && typeof b.toString === 'function' && Object.prototype.toString.call(b) === '[object URLSearchParams]') bodyPromise = Promise.resolve(b.toString());
            else bodyPromise = Promise.resolve(null);
          } else if (input && typeof input.clone === 'function') {
            bodyPromise = input.clone().text().catch(function () { return null; });
          } else {
            bodyPromise = Promise.resolve(null);
          }
        } catch (e) { bodyPromise = Promise.resolve(null); }

        var inspectQuota = false, inspectProfile = false, u0 = null;
        try {
          u0 = new URL(String(reqUrl), location.href);
          var pname = u0.pathname || '';
          var same = u0.origin === location.origin;
          var skip = /^\/_next\/static\//i.test(pname) ||
                     /\.(?:js|css|png|jpe?g|webp|gif|svg|ico|woff2?|ttf|map)(?:$|\?)/i.test(pname);
          if (same && !skip) {
            inspectQuota = (method === 'POST' && pname === '/') ||
                           /usage|subscription|quota|billing/i.test(pname);
            inspectProfile = /^\/api\//i.test(pname) && !/fileserver-read|video-proxy/i.test(pname);
            if (/profile|settings|account|user|session|bootstrap/i.test(pname)) inspectProfile = true;
            if (method === 'POST' && pname === '/' && action) {
              var known = readAction();
              if (known && known.action !== action) {
                // Once the usage action is known, do not tee unrelated server
                // actions (chat streaming) through response.clone().text().
                inspectQuota = false;
                inspectProfile = false;
              }
            }
          }
        } catch (e) {}

        var p = origFetch.apply(window, args);
        if (!inspectQuota && !inspectProfile) return p;
        try {
          p.then(function (resp) {
            try {
              if (!resp) return;
              var ct = '';
              try { ct = (resp.headers && resp.headers.get && resp.headers.get('content-type')) || ''; } catch (e) {}
              if (ct && !/json|text|javascript|xml|x-component|plain/i.test(ct)) return;
              var clen = 0;
              try { clen = parseInt((resp.headers && resp.headers.get && resp.headers.get('content-length')) || '0', 10) || 0; } catch (e) {}
              if (clen > 500000) return;
              var clone = resp.clone();
              clone.text().then(function (t) {
                if (!t || t.length > 500000) return;
                if (inspectQuota) sendQuota(t);
                if (method === 'POST' && u0 && u0.origin === location.origin &&
                    u0.pathname === '/' && action && /percentUsed|percent_used/i.test(t)) {
                  bodyPromise.then(function (b) { saveAction(action, b); });
                }
                if (inspectProfile || inspectQuota) sendProfileText(t);
              }).catch(function () {});
            } catch (e) {}
          }).catch(function () {});
        } catch (e) {}
        return p;
      };
    }

    function closeSettingsDialog() {
      var beforeHref = location.href;
      try {
        var ev = new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 27, which: 27, bubbles: true });
        document.dispatchEvent(ev);
        window.dispatchEvent(ev);
      } catch (e) {}
      setTimeout(function () {
        if (location.href !== beforeHref) {
          try { history.back(); } catch (e) {}
          return;
        }
        try {
          var els = document.querySelectorAll('button,[role="button"],[aria-label]');
          for (var i = 0; i < els.length && i < 200; i++) {
            var el = els[i];
            var lab = '';
            try { lab = (el.getAttribute('aria-label') || el.getAttribute('title') || '').trim(); } catch (e) {}
            if (/^(close|关闭|dismiss)$/i.test(lab)) {
              try { el.click(); } catch (e) {}
              break;
            }
          }
        } catch (e) {}
      }, 120);
    }

    // If no usage action is known yet, once per profile gently open Muse's
    // Settings / Usage surface so the page issues its usage server action; the
    // fetch hook above learns it and stores it for all accounts. It also lets
    // us capture the Muse profile (name/avatar) shown on that screen.
    function tryAutoDiscoverUsage() {
      if (window.__musePaused || readAction() || discoveryRunning) return;
      try { if (localStorage.getItem('__museAutoDiscoverTried')) return; } catch (e) {}
      var p = String(location.pathname || '').toLowerCase();
      if (/login|signin|sign-in|auth|oidc/.test(p)) return;
      if (!document.body) return;
      var target = null;
      try {
        var els = document.querySelectorAll('button,[role="button"],a');
        for (var i = 0; i < els.length; i++) {
          var el = els[i];
          var lab = '';
          try {
            lab = ((el.getAttribute('aria-label') || '') + ' ' +
                   (el.getAttribute('title') || '') + ' ' +
                   (el.textContent || '')).replace(/\s+/g, ' ').trim();
          } catch (e) {}
          if (/^(settings|preferences|settings & preferences|设置|偏好设置)$/i.test(lab)) {
            var rect = null;
            try { rect = el.getBoundingClientRect(); } catch (e) {}
            if (rect && rect.width > 0 && rect.height > 0) { target = el; break; }
          }
        }
      } catch (e) {}
      if (!target) return;
      try { localStorage.setItem('__museAutoDiscoverTried', '1'); } catch (e) {}
      diag('autoclick settings');
      try { target.click(); } catch (e) { return; }
      var steps = 0;
      var timer = setInterval(function () {
        if (readAction()) {
          clearInterval(timer);
          setTimeout(closeSettingsDialog, 400);
          return;
        }
        steps++;
        if (steps === 8) {
          try {
            var items = document.querySelectorAll('button,[role="button"],a,[role="tab"]');
            for (var j = 0; j < items.length; j++) {
              var it = items[j];
              var t = ((it.getAttribute('aria-label') || '') + ' ' + (it.textContent || '')).replace(/\s+/g, ' ').trim();
              if (/^(usage|用量|使用量|额度|quota|limits?|subscription|订阅|plan|套餐|计划)$/i.test(t) ||
                  (/usage|用量|额度|quota/i.test(t) && t.length < 24)) {
                try { it.click(); } catch (e) {}
                break;
              }
            }
          } catch (e) {}
        }
        if (steps >= 28) {
          clearInterval(timer);
          closeSettingsDialog();
        }
      }, 250);
    }

    scanAll();
    setTimeout(function () { scanAll(); refreshUsage(true); }, 2000);
    setTimeout(tryAutoDiscoverUsage, 5500);
    setTimeout(tryAutoDiscoverUsage, 12000);
  }

  // Inject the page-world probe as early as possible. Muse serves a CSP with a
  // per-response nonce on its script tags; wait for the first script element
  // (before async chunks execute) and reuse its nonce so the inline probe is
  // allowed to run in the real page world.
  var probeInjected = false;
  var probeObserver = null;
  var probePollTimer = null;
  function injectPageProbe() {
    if (probeInjected) return true;
    if (!document.documentElement) return false;
    var nonce = '';
    try {
      var scripts = document.scripts || [];
      for (var i = 0; i < scripts.length; i++) {
        var sc = scripts[i];
        if (!sc) continue;
        try { nonce = sc.nonce || sc.getAttribute('nonce') || ''; } catch (e) { nonce = ''; }
        if (nonce) break;
      }
    } catch (e) {}
    if (!nonce) return false;
    try {
      var s = document.createElement('script');
      s.setAttribute('nonce', nonce);
      try { s.nonce = nonce; } catch (e) {}
      s.textContent = '(' + pageProbeMain.toString() + ')();';
      (document.head || document.documentElement).appendChild(s);
      s.remove();
      probeInjected = true;
      try { if (probeObserver) probeObserver.disconnect(); } catch (e) {}
      if (probePollTimer) { clearInterval(probePollTimer); probePollTimer = null; }
      try {
        var dp = browser.runtime.sendMessage({ type: 'musedock-diag', msg: 'probe injected' });
        if (dp && dp.catch) dp.catch(function () {});
      } catch (e) {}
      requestStoredUsageAction(0);
      return true;
    } catch (e) {}
    return false;
  }
  function startProbeInjection() {
    if (injectPageProbe()) return;
    try {
      probeObserver = new MutationObserver(function () { injectPageProbe(); });
      probeObserver.observe(document.documentElement || document, { childList: true, subtree: true });
    } catch (e) {}
    var tries = 0;
    probePollTimer = setInterval(function () {
      if (injectPageProbe() || ++tries > 60) {
        clearInterval(probePollTimer);
        probePollTimer = null;
      }
    }, 50);
    setTimeout(function () {
      if (!probeInjected) {
        try {
          var s = document.createElement('script');
          s.textContent = '(' + pageProbeMain.toString() + ')();';
          (document.head || document.documentElement).appendChild(s);
          s.remove();
          probeInjected = true;
          requestStoredUsageAction(0);
        } catch (e) {}
      }
    }, 3500);
  }
  function requestStoredUsageAction(attempt) {
    try {
      var p = browser.runtime.sendMessage({ type: 'musedock-get-usage-action' });
      if (!p || typeof p.then !== 'function') return;
      p.then(function (res) {
        if (res && res.action && res.body != null) {
          window.dispatchEvent(new CustomEvent('__musedock_seed_action', {
            detail: JSON.stringify({ action: res.action, body: res.body })
          }));
        } else if (attempt < 3) {
          setTimeout(function () { requestStoredUsageAction(attempt + 1); }, 1200);
        }
      }, function () {
        if (attempt < 3) setTimeout(function () { requestStoredUsageAction(attempt + 1); }, 1200);
      });
    } catch (e) {}
  }

  var lastInputAt = 0, editableFocused = false, refreshDeferred = false;
  function isEditable(el) {
    return !!el && (el.tagName === 'TEXTAREA' || el.tagName === 'INPUT' || el.isContentEditable);
  }
  document.addEventListener('input', function () { lastInputAt = Date.now(); }, true);
  document.addEventListener('focusin', function (e) { editableFocused = isEditable(e.target); }, true);
  document.addEventListener('focusout', function () { editableFocused = false; }, true);
  function isTyping() { return editableFocused || (Date.now() - lastInputAt < 3000); }

  function scanScripts() {
    try {
      var scripts = document.scripts || [];
      var limit = Math.min(scripts.length, 80);
      for (var i = 0; i < limit; i++) {
        var t = scripts[i] && scripts[i].textContent;
        if (!t || t.length > 1500000) continue;
        if (t.indexOf('percentUsed') >= 0 || t.indexOf('percent_used') >= 0 ||
            t.indexOf('usagePercent') >= 0 || t.indexOf('usedPercent') >= 0) {
          if (scanText(t)) return true;
        }
        if (t.indexOf('muse_profile') >= 0 || t.indexOf('museProfile') >= 0 ||
            t.indexOf('profile_picture_url') >= 0 || t.indexOf('profilePictureUrl') >= 0) {
          var pp = profileFromText(t);
          if (pp) reportProfile(pp);
        }
      }
    } catch (e) {}
    return false;
  }

  function scanAll() {
    if (isTyping() || window.__musePaused) return;
    var bodyText = '';
    try { bodyText = document.body ? document.body.innerText : ''; } catch (e) {}
    if (scanText(bodyText)) return;
    scanScripts();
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
    scanAll();
  };

  setInterval(function () { window.__museRefreshUsage(); }, 600000);
  setInterval(scanAll, 8000);
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', scanAll);
  }
  document.addEventListener('visibilitychange', function () {
    if (!document.hidden) { scanAll(); window.__museRefreshUsage(); }
  });
  setTimeout(scanAll, 1200);
  setTimeout(scanAll, 3000);
  setTimeout(function () { window.__museRefreshUsage(); }, 3500);

  if (document.documentElement) {
    startProbeInjection();
  } else {
    document.addEventListener('DOMContentLoaded', startProbeInjection);
    var bootTimer = setInterval(function () {
      if (document.documentElement) {
        clearInterval(bootTimer);
        startProbeInjection();
      }
    }, 10);
  }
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
      if (res && res.appearance && window.__museSetAppearance) {
        try { window.__museSetAppearance(res.appearance); } catch (e) {}
      }
      if (res && res.action) run(res.action);
    }, function () { busy = false; });
  }
  var pollStarted = false;
  function startPoll(){
    if (pollStarted) return;
    pollStarted = true;
    setInterval(poll, 500);
    poll();
  }
  // Keep document_start for page fetch hooks, but only report page heartbeat
  // after the document is parsed so the loading overlay is not dismissed on a
  // still-blank page.
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', startPoll);
  } else {
    startPoll();
  }
})();


// Login helper borrowed from MuseLauncher: polyfills + unlock Continue button.
(function(){
  if (window.__museLoginFix) return; window.__museLoginFix = true;
  try {
    if (!Object.hasOwn) Object.hasOwn = function(o,k){ return Object.prototype.hasOwnProperty.call(o,k); };
    if (!Array.prototype.at) Array.prototype.at = function(n){ n = Math.trunc(n)||0; if(n<0) n+=this.length; return this[n]; };
    if (!String.prototype.at) String.prototype.at = function(n){ n = Math.trunc(n)||0; if(n<0) n+=this.length; return this[n]; };
    if (!Array.prototype.findLast) Array.prototype.findLast = function(f){ for(var i=this.length-1;i>=0;i--){ if(f(this[i],i,this)) return this[i]; } return undefined; };
    if (!Array.prototype.findLastIndex) Array.prototype.findLastIndex = function(f){ for(var i=this.length-1;i>=0;i--){ if(f(this[i],i,this)) return i; } return -1; };
    if (!Array.prototype.toReversed) Array.prototype.toReversed = function(){ return this.slice().reverse(); };
    if (!Array.prototype.toSorted) Array.prototype.toSorted = function(f){ return this.slice().sort(f); };
    if (!Array.prototype.toSpliced) Array.prototype.toSpliced = function(){ var a=this.slice(); a.splice.apply(a,arguments); return a; };
    if (!Array.prototype.with) Array.prototype.with = function(i,v){ var a=this.slice(); a[i<0?a.length+i:i]=v; return a; };
    if (!window.structuredClone) window.structuredClone = function(v){ return v===undefined?undefined:JSON.parse(JSON.stringify(v)); };
    if (!Promise.withResolvers) Promise.withResolvers = function(){ var resolve,reject; var promise=new Promise(function(res,rej){resolve=res;reject=rej;}); return {promise:promise,resolve:resolve,reject:reject}; };
    if (window.AbortSignal && !AbortSignal.timeout) AbortSignal.timeout = function(ms){ var c=new AbortController(); setTimeout(function(){ try{c.abort();}catch(e){} },ms); return c.signal; };
    if (window.URL && !URL.canParse) URL.canParse = function(u,b){ try{ new URL(u,b); return true; }catch(e){ return false; } };
    if (!window.queueMicrotask) window.queueMicrotask = function(cb){ Promise.resolve().then(cb); };
    if (window.crypto && !crypto.randomUUID) crypto.randomUUID = function(){ return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g,function(c){ var r=Math.random()*16|0; var v=c==='x'?r:(r&0x3|0x8); return v.toString(16); }); };
  } catch(e){}
  // 继续按钮灰色解除：在 muse.ai 域名下登录表单（以及任意 auth/login 页）、
  // 且输入框已有内容时，把「继续/Continue」按钮的 disabled 去掉并恢复可点样式。
  // 输入为空时不动，避免绕过正常校验。
  function fixContinue(){
    try {
      var path = location.pathname.toLowerCase();
      var host = location.hostname.toLowerCase();
      var onMuse = /(^|\.)muse\.ai$/.test(host);
      if (!onMuse && !/login|signin|sign-in|auth/.test(path) && host.indexOf('auth.') !== 0) return;
      var inputs = document.querySelectorAll('input[type=email],input[type=text],input[type=tel],input:not([type])');
      var hasValue = false;
      for (var i=0;i<inputs.length;i++){ if ((inputs[i].value||'').trim().length > 2) { hasValue = true; break; } }
      if (!hasValue) return;
      var btns = document.querySelectorAll('button,[role=button],input[type=submit]');
      for (var j=0;j<btns.length;j++){
        var b = btns[j];
        var txt = ((b.textContent || b.value || '') + '').trim();
        if (!/^(继续|Continue|下一步|Next|登录|Sign in|Log in)$/i.test(txt)) continue;
        if (b.disabled) b.disabled = false;
        b.removeAttribute('disabled');
        b.setAttribute('aria-disabled','false');
        b.style.pointerEvents = 'auto';
        b.style.opacity = '1';
        b.style.cursor = 'pointer';
      }
    } catch(e){}
  }
  document.addEventListener('input', function(){ setTimeout(fixContinue, 50); }, true);
  document.addEventListener('change', function(){ setTimeout(fixContinue, 50); }, true);
  document.addEventListener('DOMContentLoaded', fixContinue);
  setInterval(fixContinue, 800);
})();

// Text selection / long-press menu helper borrowed from MuseLauncher.
(function(){
  if (window.__museTextSelect) return; window.__museTextSelect = true;
  var oPD = Event.prototype.preventDefault;
  Event.prototype.preventDefault = function(){
    if (this.type === 'selectstart' || this.type === 'contextmenu') return;
    return oPD.call(this);
  };
  // 网页自己的长按菜单（表情反应/回复/复制/共享页面）与选字复制冲突：
  // contextmenu 在捕获阶段彻底截断，不让页面收到
  ['contextmenu'].forEach(function(type){
    document.addEventListener(type, function(e){
      e.preventDefault(); e.stopPropagation(); e.stopImmediatePropagation();
    }, true);
    window.addEventListener(type, function(e){
      e.preventDefault(); e.stopPropagation(); e.stopImmediatePropagation();
    }, true);
  });
  document.addEventListener('selectstart', function(e){ e.stopPropagation(); }, true);
  // 页面菜单多半是 pointerdown/touchstart 后自己计时弹的，拦 contextmenu 不够：
  // 按住超过 300ms 还没松手，就给页面补发 pointercancel/touchcancel，
  // 页面自己的长按计时会被取消；原生选字走 UIKit 手势，不受合成事件影响。
  // 输入框/按钮/链接不干预，点击、输入、滚动照常。
  var cancelTimer = null;
  // 触发来源追踪：兜底隐藏只许藏长按弹出的菜单，点三个点（…）按钮
  // 点击弹出的同一个菜单必须正常显示
  var lastLongPressAt = 0;   // 最近一次长按（按住>300ms，非交互元素）时刻
  var lastClickAt = 0;       // 最近一次点击（交互元素按下/短按松手）时刻
  var killedBoxes = [];      // 被兜底隐藏过的菜单容器，点击时要恢复
  function restoreKilledMenus(){
    for (var i = 0; i < killedBoxes.length; i++){
      try{
        killedBoxes[i].style.removeProperty('display');
        if (killedBoxes[i].dataset) delete killedBoxes[i].dataset.museMenuKilled;
      }catch(e){}
    }
    killedBoxes = [];
  }
  function isMenuButton(el){
    // 消息旁三个点（…）可能不是 button 元素，按文字/aria-label 识别
    var node = el;
    for (var i = 0; i < 4 && node; i++, node = node.parentElement){
      var label = (node.getAttribute && (node.getAttribute('aria-label') || '')) || '';
      if (/更多|选项|options|more|menu/i.test(label)) return true;
      var txt = (node.textContent || '').replace(/\s+/g, '');
      if (txt === '…' || txt === '...' || txt === '···' || txt === '⋯') return true;
      if (txt.length > 3) break;
    }
    return false;
  }
  function isInteractive(el){
    return !!(el && el.closest &&
      el.closest('input,textarea,[contenteditable="true"],button,a,[role="button"],select')) ||
      isMenuButton(el);
  }
  function armCancel(target, x, y){
    clearTimeout(cancelTimer);
    if (!target || isInteractive(target)) return;
    cancelTimer = setTimeout(function(){
      lastLongPressAt = Date.now();
      try{
        target.dispatchEvent(new PointerEvent('pointercancel',
          {bubbles:true, cancelable:true, clientX:x, clientY:y, pointerType:'touch'}));
      }catch(e){}
      try{
        var t = new Touch({identifier:0, target:target, clientX:x, clientY:y});
        target.dispatchEvent(new TouchEvent('touchcancel',
          {bubbles:true, cancelable:true, touches:[], targetTouches:[], changedTouches:[t]}));
      }catch(e){}
    }, 300);
  }
  var downAt = 0;
  document.addEventListener('pointerdown', function(e){
    if (e.pointerType && e.pointerType !== 'touch') return;
    downAt = Date.now();
    if (isInteractive(e.target)){
      // 点三个点等按钮：这是点击触发，恢复此前误藏的菜单容器，
      // 并标记点击时刻，兜底隐藏不得再藏这次弹出的菜单
      lastClickAt = downAt;
      restoreKilledMenus();
      return;
    }
    armCancel(e.target, e.clientX, e.clientY);
  }, true);
  document.addEventListener('pointerup', function(e){
    clearTimeout(cancelTimer);
    // 短按松手（<300ms）算点击：随后弹出的菜单是点击触发，不许藏
    if (downAt && Date.now() - downAt < 300) lastClickAt = Date.now();
    downAt = 0;
  }, true);
  document.addEventListener('pointercancel', function(){
    clearTimeout(cancelTimer); downAt = 0;
  }, true);
  document.addEventListener('click', function(e){
    if (isInteractive(e.target)){ lastClickAt = Date.now(); restoreKilledMenus(); }
  }, true);
  // 兜底：长按弹出的菜单若还是出现，按特征（回复+共享页面、文字很短）
  // 直接隐藏，只藏菜单容器，不动聊天内容。
  // 区分触发来源：只有菜单出现在长按后 2 秒内、且其间没有点击，
  // 才认定是长按触发；点三个点弹出的菜单一律放行。
  var lastKill = 0;
  function killPageMenu(){
    var now = Date.now();
    if (now - lastKill < 400) return;
    if (now - lastLongPressAt > 2000) return;
    if (lastClickAt > lastLongPressAt) return;
    lastKill = now;
    try{
      var nodes = document.querySelectorAll('div,section,aside,[role="menu"],[role="dialog"]');
      for (var i = 0; i < nodes.length; i++){
        var el = nodes[i];
        if (el.dataset && el.dataset.museMenuKilled) continue;
        var txt = (el.textContent || '').replace(/\s+/g, '');
        if (txt.length > 60) continue;
        if (txt.indexOf('共享页面') < 0 || txt.indexOf('回复') < 0) continue;
        var box = el;
        while (box.parentElement){
          var ptxt = (box.parentElement.textContent || '').replace(/\s+/g, '');
          if (ptxt.length > 80) break;
          box = box.parentElement;
        }
        if (box === document.body || box === document.documentElement) continue;
        box.style.setProperty('display', 'none', 'important');
        if (box.dataset) box.dataset.museMenuKilled = '1';
        if (killedBoxes.indexOf(box) < 0) killedBoxes.push(box);
      }
    }catch(e){}
  }
  var pressTimer = null, pressX = 0, pressY = 0;
  function selectAt(x, y){
    try{
      var range = null;
      if (document.caretRangeFromPoint) range = document.caretRangeFromPoint(x, y);
      if (!range || !range.startContainer || range.startContainer.nodeType !== 3) return;
      var node = range.startContainer, text = node.textContent || '';
      if (!text.trim()) return;
      var i = Math.min(range.startOffset, text.length - 1);
      var a = i, b = i;
      while (a > 0 && !/\s/.test(text[a-1])) a--;
      while (b < text.length && !/\s/.test(text[b])) b++;
      if (b - a < 1) { a = 0; b = text.length; }
      var r = document.createRange();
      r.setStart(node, a); r.setEnd(node, b);
      var sel = window.getSelection();
      sel.removeAllRanges(); sel.addRange(r);
    }catch(e){}
  }
  document.addEventListener('touchstart', function(e){
    if (!e.touches || e.touches.length !== 1) return;
    var t = e.touches[0]; pressX = t.clientX; pressY = t.clientY;
    var target = e.target;
    if (isInteractive(target)) return;
    clearTimeout(pressTimer);
    pressTimer = setTimeout(function(){
      lastLongPressAt = Date.now();
      selectAt(pressX, pressY);
    }, 450);
  }, true);
  ['touchmove','touchend','touchcancel','scroll'].forEach(function(type){
    document.addEventListener(type, function(e){
      if (type === 'touchmove' && e.touches && e.touches[0]){
        var dx = e.touches[0].clientX - pressX, dy = e.touches[0].clientY - pressY;
        if (dx*dx + dy*dy < 100) return;
      }
      clearTimeout(pressTimer);
    }, true);
  });
  function apply(){
    try{
      var st = document.getElementById('__muse_text_select');
      if (!st){
        st = document.createElement('style');
        st.id = '__muse_text_select';
        (document.head || document.documentElement).appendChild(st);
      }
      var css =
        '*, *::before, *::after {' +
        ' -webkit-user-select: text !important; user-select: text !important;' +
        ' -webkit-touch-callout: default !important; }' +
        'img, video { -webkit-user-drag: none !important; }' +
        '::selection { background: rgba(10,132,255,.35); }';
      if (st.textContent !== css) st.textContent = css;
      document.querySelectorAll('[oncontextmenu],[onselectstart]').forEach(function(el){
        el.removeAttribute('oncontextmenu'); el.removeAttribute('onselectstart');
      });
      killPageMenu();
    }catch(e){}
  }
  apply();
  document.addEventListener('DOMContentLoaded', apply);
  setInterval(apply, 5000);
  var applyTimer = null;
  function scheduleApply(){
    if (applyTimer) return;
    applyTimer = setTimeout(function(){ applyTimer = null; apply(); }, 900);
  }
  function observeDoc(){
    if (!document.documentElement) { setTimeout(observeDoc, 30); return; }
    try{
      new MutationObserver(scheduleApply)
        .observe(document.documentElement, {childList:true, subtree:true});
    }catch(e){}
  }
  observeDoc();
})();

// Appearance override (system / light / dark), controlled from Settings via /state.
(function(){
  if (window.__museAppearance) return; window.__museAppearance = true;
  var mode = 'system';
  try {
    var saved = localStorage.getItem('__museAppearanceMode');
    if (saved === 'light' || saved === 'dark' || saved === 'system') mode = saved;
  } catch(e){}
  window.__museAppearanceMode = mode;
  var origMatchMedia = window.matchMedia ? window.matchMedia.bind(window) : null;
  function isDark(){
    if (window.__museAppearanceMode === 'dark') return true;
    if (window.__museAppearanceMode === 'light') return false;
    return origMatchMedia ? origMatchMedia('(prefers-color-scheme: dark)').matches : false;
  }
  if (origMatchMedia) {
    window.matchMedia = function(query){
      var q = String(query);
      if (/prefers-color-scheme/.test(q)) {
        var wantDark = /dark/.test(q);
        var matches = wantDark ? isDark() : !isDark();
        return {
          matches: matches, media: q, onchange: null,
          addListener: function(){}, removeListener: function(){},
          addEventListener: function(){}, removeEventListener: function(){},
          dispatchEvent: function(){ return false; }
        };
      }
      return origMatchMedia(query);
    };
  }
  function apply(){
    try {
      var dark = isDark();
      var root = document.documentElement;
      if (root) {
        root.style.colorScheme = dark ? 'dark' : 'light';
        root.setAttribute('data-muse-appearance', dark ? 'dark' : 'light');
      }
      var meta = document.querySelector('meta[name="color-scheme"]');
      if (!meta && document.head) {
        meta = document.createElement('meta');
        meta.setAttribute('name', 'color-scheme');
        document.head.appendChild(meta);
      }
      if (meta) meta.setAttribute('content', dark ? 'dark' : 'light');
    } catch(e){}
  }
  window.__museSetAppearance = function(m){
    window.__museAppearanceMode = m;
    try { localStorage.setItem('__museAppearanceMode', m); } catch(e){}
    apply();
  };
  apply();
  document.addEventListener('DOMContentLoaded', apply);
})();
