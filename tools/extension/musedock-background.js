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
})();
