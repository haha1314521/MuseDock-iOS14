// Background script for the MuseDock helper (loaded beside the readerview
// built-in extension). Relays scraped usage and Muse login-cookie state to
// the native dylib's loopback control server (ports 45789-45798).
(function () {
  var PORTS = [];
  for (var p = 45789; p <= 45798; p++) PORTS.push(p);

  function report(path) {
    var i = 0;
    function tryNext() {
      if (i >= PORTS.length) return Promise.resolve(false);
      var url = 'http://127.0.0.1:' + PORTS[i] + path;
      i++;
      return fetch(url, { method: 'GET', mode: 'no-cors', cache: 'no-store' })
        .then(function () { return true; })
        .catch(function () { return tryNext(); });
    }
    return tryNext();
  }

  report('/diag?msg=' + encodeURIComponent('bg ready'));

  function nativeGet(path) {
    var i = 0;
    function tryNext() {
      if (i >= PORTS.length) return Promise.resolve(null);
      var url = 'http://127.0.0.1:' + PORTS[i] + path;
      i++;
      return fetch(url, { method: 'GET', cache: 'no-store' })
        .then(function (resp) {
          if (!resp.ok) return null;
          return resp.text();
        })
        .catch(function () { return tryNext(); });
    }
    return tryNext();
  }

  function pollCommand() {
    var i = 0;
    function tryNext() {
      if (i >= PORTS.length) return Promise.resolve(null);
      var url = 'http://127.0.0.1:' + PORTS[i] + '/state';
      i++;
      return fetch(url, { method: 'GET', cache: 'no-store' })
        .then(function (resp) {
          if (resp.status === 204) return null;
          if (!resp.ok) return null;
          return resp.text().then(function (t) {
            t = (t || '').trim();
            if (!t) return null;
            var idx = t.indexOf('|');
            var appearance = idx >= 0 ? t.slice(0, idx) : t;
            var action = idx >= 0 ? t.slice(idx + 1) : '';
            return { appearance: appearance, action: action };
          });
        })
        .catch(function () { return tryNext(); });
    }
    return tryNext();
  }

  try {
    browser.runtime.onMessage.addListener(function (message) {
      if (!message) return;
      if (message.type === 'musedock-usage') {
        var v = Number(message.percent);
        if (isFinite(v) && v >= 0 && v <= 100) {
          report('/usage?percent=' + encodeURIComponent(String(v)));
        }
        return;
      }
      if (message.type === 'musedock-profile') {
        var name = message.name || '';
        var avatar = message.avatar || '';
        if (name || avatar) {
          report('/profile?name=' + encodeURIComponent(String(name)) +
                 '&avatar=' + encodeURIComponent(String(avatar)));
        }
        return;
      }
      if (message.type === 'musedock-usage-action') {
        var action = message.action || '';
        var body = message.body;
        if (action && body != null) {
          report('/usageaction?action=' + encodeURIComponent(String(action)) +
                 '&body=' + encodeURIComponent(String(body)));
        }
        return;
      }
      if (message.type === 'musedock-diag') {
        var dm = String(message.msg || '').slice(0, 240);
        if (dm) report('/diag?msg=' + encodeURIComponent(dm));
        return;
      }
      if (message.type === 'musedock-get-usage-action') {
        return nativeGet('/getusageaction').then(function (text) {
          if (!text) return null;
          try { return JSON.parse(text); } catch (e) { return null; }
        });
      }
      if (message.type === 'musedock-poll') {
        return pollCommand();
      }
    });
  } catch (e) {}

  var lastOnline = null, checking = false;
  function checkOnline() {
    if (checking) return;
    checking = true;
    function finish(online) {
      checking = false;
      if (online === lastOnline) return;
      lastOnline = online;
      report('/online?value=' + (online ? '1' : '0'));
    }
    function inspect(cookies) {
      var online = false;
      try {
        for (var i = 0; i < (cookies || []).length; i++) {
          var c = cookies[i];
          if (c && c.name === 'hatch_sess' && c.value) { online = true; break; }
        }
      } catch (e) {}
      finish(online);
    }
    try {
      if (browser.cookies && browser.cookies.getAll) {
        browser.cookies.getAll({ domain: 'muse.ai' }).then(inspect, function () {
          browser.cookies.getAll({ url: 'https://muse.ai/' }).then(inspect, function () { finish(false); });
        });
      } else {
        finish(false);
      }
    } catch (e) {
      finish(false);
    }
  }

  checkOnline();
  setInterval(checkOnline, 5000);
  try {
    if (browser.cookies && browser.cookies.onChanged) {
      browser.cookies.onChanged.addListener(function () {
        lastOnline = null;
        checkOnline();
      });
    }
  } catch (e) {}
  try {
    if (browser.tabs && browser.tabs.onUpdated) {
      browser.tabs.onUpdated.addListener(function () { lastOnline = null; checkOnline(); });
    }
  } catch (e) {}

  // Muse 账号资料：后台用扩展 fetch（同源 cookie + 当前 Gecko profile 代理）读
  // /api/session，把 muse_profile.name / profile_picture_url 报给原生，自动更新
  // 账号名和头像。
  var lastProfileSig = '';
  function findProfileObject(obj, depth) {
    if (!obj || typeof obj !== 'object' || depth > 6) return null;
    if (typeof obj.name === 'string' && typeof obj.profile_picture_url === 'string') {
      return { name: obj.name, avatar: obj.profile_picture_url };
    }
    if (typeof obj.display_name === 'string' && typeof obj.profile_pic_url === 'string') {
      return { name: obj.display_name, avatar: obj.profile_pic_url };
    }
    for (var k in obj) {
      if (!Object.prototype.hasOwnProperty.call(obj, k)) continue;
      var r = findProfileObject(obj[k], depth + 1);
      if (r) return r;
    }
    return null;
  }
  function unescapeProfileStr(s) {
    s = String(s);
    for (var pass = 0; pass < 3; pass++) {
      var next = s.replace(/\\(["\\\/])/g, '$1').replace(/\\u0026/gi, '&').replace(/\\u002F/gi, '/');
      if (next === s) break;
      s = next;
    }
    return s;
  }
  function profileFromText(t) {
    if (!t) return null;
    try {
      var p = findProfileObject(JSON.parse(t), 0);
      if (p) return { name: p.name, avatar: unescapeProfileStr(p.avatar) };
    } catch (e) {}
    if (t.indexOf('muse_profile') >= 0 || t.indexOf('profile_picture_url') >= 0) {
      var i = t.indexOf('muse_profile');
      var seg = i >= 0 ? t.slice(i, i + 1600) : t.slice(0, 4000);
      var nm = seg.match(/\\?"name\\?"\s*:\s*\\?"((?:\\.|[^"\\])*?)\\?"/);
      var av = seg.match(/\\?"profile_picture_url\\?"\s*:\s*\\?"((?:\\.|[^"\\])*?)\\?"/);
      if (nm && av) {
        return { name: unescapeProfileStr(nm[1]), avatar: unescapeProfileStr(av[1]) };
      }
    }
    return null;
  }
  var profileBusy = false;
  var PROFILE_URLS = [
    'https://muse.ai/api/session'
  ];
  function checkProfile() {
    if (profileBusy) return;
    profileBusy = true;
    var idx = 0;
    function next() {
      if (idx >= PROFILE_URLS.length) {
        profileBusy = false;
        return;
      }
      var url = PROFILE_URLS[idx++];
      try {
        fetch(url, { credentials: 'include', cache: 'no-store', headers: { 'Accept': 'application/json, text/plain, */*' } })
          .then(function (r) { return r && r.ok ? r.text() : ''; })
          .then(function (t) {
            var prof = profileFromText(t);
            if (prof && prof.name && prof.avatar) {
              profileBusy = false;
              var sig = prof.name + '|' + prof.avatar;
              if (sig === lastProfileSig) return;
              lastProfileSig = sig;
              report('/profile?name=' + encodeURIComponent(prof.name) + '&avatar=' + encodeURIComponent(prof.avatar));
              return;
            }
            next();
          }, function () { next(); });
      } catch (e) { next(); }
    }
    next();
  }
  checkProfile();
  setInterval(checkProfile, 15000);
  try {
    if (browser.tabs && browser.tabs.onUpdated) browser.tabs.onUpdated.addListener(function () { setTimeout(checkProfile, 1500); });
  } catch (e) {}
  try {
    if (browser.cookies && browser.cookies.onChanged) browser.cookies.onChanged.addListener(function () { setTimeout(checkProfile, 1500); });
  } catch (e) {}
})();
