// Runs in the real muse.ai page world (manifest content_scripts world=MAIN).
// Firefox 128+ (Reynard Gecko 162) injects this at document_start and bypasses
// Muse's strict CSP, so wrapping window.fetch keeps Muse's same-origin
// principal (no login 403) while capturing quota server actions and profiles.
(function () {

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
    fire('__musedock_page_ready', '1');
    diag('main probe active');
    setTimeout(function () { fire('__musedock_page_ready', '1'); }, 700);
})();
