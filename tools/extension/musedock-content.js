// Injected into every muse.ai page by the built-in readerview WebExtension
// (patched into the app bundle at document_start). Scrapes Muse's usage
// percent from page fetch/XHR responses, embedded Next.js script payloads and
// visible DOM, then reports it to the native dylib's local control server.
(function () {
  if (!/(^|\.)muse\.ai$/i.test(location.hostname)) return;
  if (window.__museDockUsageProbe) return;
  window.__museDockUsageProbe = true;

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

  function parsePercentUsed(t) {
    if (!t || typeof t !== 'string') return null;
    if (t.indexOf('percentUsed') < 0 && t.indexOf('percent_used') < 0 &&
        t.indexOf('usagePercent') < 0 && t.indexOf('usedPercent') < 0 &&
        t.indexOf('usage_percent') < 0 && t.indexOf('weeklyPercentUsed') < 0) {
      return null;
    }
    var re = /(?:\\?["'])?(?:percentUsed|percent_used|usagePercent|usedPercent|usage_percent|weeklyPercentUsed)(?:\\?["'])?\s*[:=]\s*(?:\\?["'])?(\d{1,3}(?:\.\d+)?)/i;
    var m = t.match(re);
    if (!m) return null;
    var v = parseFloat(m[1]);
    return (isFinite(v) && v >= 0 && v <= 100) ? v : null;
  }

  function scanText(t) {
    if (!t) return false;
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

  // Page scripts may run in a separate JS compartment from the content
  // script, so window.fetch overrides made here only take effect if applied
  // to wrappedJSObject. Install the hanging hooks there before page scripts
  // issue their initial data requests.
  var PAGE = window;
  try { if (window.wrappedJSObject) PAGE = window.wrappedJSObject; } catch (e) {}
  var rawFetch = window.fetch;

  function installPageFetch() {
    var origFetch = null;
    try { origFetch = PAGE.fetch; } catch (e) {}
    if (typeof origFetch !== 'function') return;
    try { if (PAGE.__museDockFetchWrapped) return; } catch (e) {}

    function wrappedFetch() {
      var args = arguments;
      var input = args[0], init = args[1] || {};
      var reqUrl = (input && input.url) ? input.url : input;
      var method = String(init.method || (input && input.method) || 'GET').toUpperCase();
      var action = null;
      try {
        action = headerVal(init.headers, 'next-action') ||
                 headerVal(input && input.headers, 'next-action');
      } catch (e) {}
      var bodyPromise;
      try {
        if (init.body != null) {
          bodyPromise = Promise.resolve(typeof init.body === 'string' ? init.body : null);
        } else if (input && typeof input.clone === 'function') {
          bodyPromise = Promise.resolve(input.clone().text()).catch(function () { return null; });
        } else {
          bodyPromise = Promise.resolve(null);
        }
      } catch (e) { bodyPromise = Promise.resolve(null); }

      var inspect = false, u0 = null;
      try {
        u0 = new URL(String(reqUrl), location.href);
        var pname = u0.pathname || '';
        var skipStatic = /^\/_next\/static\//i.test(pname) ||
          /\.(?:js|css|png|jpe?g|webp|gif|svg|ico|woff2?|ttf|map)(?:$|\?)/i.test(pname);
        inspect = u0.origin === location.origin && !skipStatic;
      } catch (e) {}

      var p = origFetch.apply(PAGE, args);
      if (!inspect) return p;
      try {
        p.then(function (resp) {
          try {
            var ct = '';
            try {
              ct = (resp && resp.headers && resp.headers.get && resp.headers.get('content-type')) || '';
            } catch (e) {}
            if (ct && !/json|text|javascript|xml|x-component|plain/i.test(ct)) return;
            var clen = 0;
            try {
              clen = parseInt((resp.headers && resp.headers.get && resp.headers.get('content-length')) || '0', 10) || 0;
            } catch (e) {}
            if (clen > 800000) return;
            var clone = resp.clone();
            clone.text().then(function (t) {
              if (!t || t.length >= 1000000) return;
              var pv = parsePercentUsed(t);
              if (pv !== null) {
                send(pv);
              } else {
                scanText(t);
              }
              try {
                if (method === 'POST' && u0 && u0.origin === location.origin &&
                    u0.pathname === '/' && action && t.indexOf('percentUsed') >= 0) {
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
            }).catch(function () {});
          } catch (e) {}
        }).catch(function () {});
      } catch (e) {}
      return p;
    }

    try {
      if (typeof exportFunction === 'function') {
        PAGE.fetch = exportFunction(wrappedFetch, PAGE);
      } else {
        PAGE.fetch = wrappedFetch;
      }
      try { PAGE.__museDockFetchWrapped = true; } catch (e) {}
    } catch (e) {}
  }

  installPageFetch();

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
    var action = null, body = null;
    try {
      action = localStorage.getItem('__museUsageAction');
      body = localStorage.getItem('__museUsageBody');
    } catch (e) {}
    if (!action || body == null) { scanAll(); return; }
    if (!rawFetch) return;
    rawFetch('/', {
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
  // 继续按钮灰色解除：仅在登录相关页面、且输入框已有内容时，
  // 把「继续/Continue」按钮的 disabled 去掉并恢复可点样式。
  // 输入为空时不动，避免绕过正常校验。
  function fixContinue(){
    try {
      var path = location.pathname.toLowerCase();
      var host = location.hostname.toLowerCase();
      if (!/login|signin|sign-in|auth/.test(path) && host.indexOf('auth.') !== 0) return;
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
