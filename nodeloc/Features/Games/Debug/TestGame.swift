//
//  TestGame.swift
//  nodeloc
//
//  DEBUG ONLY. The files of the built-in container test game. Plain HTML/JS,
//  nothing loaded from outside the package, so it also shows whether the CSP
//  and the `nlgame://` scheme let a real game work.
//

#if DEBUG
import Foundation

enum TestGame {
    static let manifest = #"""
    {
      "schema": 1,
      "id": "nl-test-game",
      "name": "容器测试游戏",
      "version": "0.1.0",
      "build": 1,
      "entry": "index.html",
      "engine": "vanilla",
      "orientation": "landscape",
      "statusBar": "hidden",
      "deferSystemGestures": true,
      "background": "#0b3d2e",
      "sdk": ">=1.0 <2",
      "scopes": ["game.identity", "game.audio", "game.haptics", "game.share", "game.energy.read", "game.energy.stake", "game.energy.pay"],
      "audio": { "preload": ["sfx/click.wav", "sfx/deal.wav"], "bgm": "bgm/loop.wav" },
      "network": { "connect": [], "img": [] },
      "ageRating": "18+"
    }
    """#

    static let html = #"""
    <!doctype html>
    <html lang="zh">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover">
    <title>Container test</title>
    <style>
      html, body { margin: 0; height: 100%; background: #0b3d2e; color: #e8f5ee; font: 13px -apple-system, system-ui, sans-serif;
                   -webkit-user-select: none; user-select: none; -webkit-touch-callout: none; overflow: hidden; }
      #wrap { position: absolute; inset: 0; display: flex; gap: 10px;
              padding: max(10px, env(safe-area-inset-top)) max(10px, env(safe-area-inset-right)) max(10px, env(safe-area-inset-bottom)) max(10px, env(safe-area-inset-left)); box-sizing: border-box; }
      #left { flex: 1.2; display: flex; flex-direction: column; gap: 8px; min-width: 0; }
      canvas { flex: 1; width: 100%; min-height: 0; background: #0f5a43; border-radius: 12px; touch-action: none; }
      #buttons { display: flex; flex-wrap: wrap; gap: 6px; }
      button { border: 0; border-radius: 8px; padding: 7px 10px; background: #e8f5ee; color: #0b3d2e; font-weight: 600; font-size: 12px; }
      button:active { opacity: .6; }
      #right { flex: 1; display: flex; flex-direction: column; gap: 6px; min-width: 0; }
      #checks, #log { background: rgba(0,0,0,.25); border-radius: 10px; padding: 8px; font: 11px ui-monospace, Menlo, monospace; overflow: auto; }
      #checks { flex: 0 0 auto; }
      #log { flex: 1; white-space: pre-wrap; word-break: break-all; }
      .ok { color: #7dffb0 } .bad { color: #ff8a80 }
    </style>
    </head>
    <body>
    <div id="wrap">
      <div id="left">
        <canvas id="board"></canvas>
        <div id="buttons"></div>
      </div>
      <div id="right">
        <div id="checks">checking…</div>
        <div id="log"></div>
      </div>
    </div>
    <script src="js/nl-sdk-shim.js"></script>
    <script src="js/game.js"></script>
    </body>
    </html>
    """#

    /// A minimal stand-in for `@nodeloc/game-sdk`, speaking the §6.2 wire
    /// protocol to the iOS host.
    static let shim = #"""
    (function () {
      'use strict';
      var host = window.__NL_NATIVE__ || null;
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.nlBridge;
      var seq = 0, nextHandle = 1, listeners = {};

      function call(method, params, timeoutMs) {
        if (!handler) return Promise.reject({ code: 'NOT_SUPPORTED', message: 'no native host' });
        var id = 'c' + (++seq);
        var reply = handler.postMessage({ v: 1, id: id, method: method, params: params || {} }).then(function (r) {
          if (r && r.ok) return r.result;
          throw (r && r.error) || { code: 'INTERNAL', message: 'empty reply' };
        });
        if (timeoutMs === 0) return reply;
        return Promise.race([reply, new Promise(function (_, reject) {
          setTimeout(function () { reject({ code: 'INTERNAL', message: method + ' timed out' }); }, timeoutMs || 5000);
        })]);
      }

      function fire(method, params) {
        if (!handler) return;
        handler.postMessage({ v: 1, method: method, params: params || {} }).catch(function () {});
      }

      window.__nlDispatch = function (message) {
        (listeners[message.event] || []).forEach(function (cb) { try { cb(message.data || {}); } catch (e) {} });
      };

      window.nl = {
        version: '0.0.1-shim',
        platform: host ? host.platform : 'web',
        ready: function () { fire('ready'); },
        setLoadingProgress: function (p) { fire('setLoadingProgress', { p: p }); },
        exit: function () { fire('exit'); },
        lifecycle: {
          on: function (evt, cb) { (listeners['lifecycle.' + evt] = listeners['lifecycle.' + evt] || []).push(cb); },
          setExitGuard: function (on, message) { fire('lifecycle.setExitGuard', { on: !!on, message: message }); }
        },
        system: { getInfo: function () { return call('system.getInfo'); } },
        ui: {
          getCapsuleRect: function () { return call('ui.getCapsuleRect'); },
          toast: function (text) { fire('ui.toast', { text: String(text) }); },
          requestFullscreen: function () { return call('ui.requestFullscreen'); }
        },
        audio: {
          preload: function (keys) { return call('audio.preload', { keys: keys }, 15000); },
          play: function (key, opts) {
            var handle = nextHandle++;
            var o = opts || {};
            fire('audio.play', { key: key, handle: handle, volume: o.volume, loop: o.loop, rate: o.rate });
            return handle;
          },
          stop: function (handle) { fire('audio.stop', { handle: handle }); },
          bgm: {
            play: function (key, opts) { var o = opts || {}; fire('audio.bgm.play', { key: key, volume: o.volume, fadeMs: o.fadeMs }); },
            pause: function () { fire('audio.bgm.pause'); },
            resume: function () { fire('audio.bgm.resume'); },
            stop: function () { fire('audio.bgm.stop'); }
          },
          setMasterVolume: function (v) { fire('audio.setMasterVolume', { v: v }); },
          setMuted: function (muted) { fire('audio.setMuted', { muted: !!muted }); }
        },
        haptics: {
          impact: function (style) { fire('haptics.impact', { style: style || 'medium' }); },
          notify: function (type) { fire('haptics.notify', { type: type || 'success' }); },
          selection: function () { fire('haptics.selection'); }
        },
        auth: {
          getUser: function () { return call('auth.getUser'); },
          getToken: function () { return call('auth.getToken'); }
        },
        energy: {
          getWallet: function () { return call('energy.getWallet'); },
          claimDaily: function () { return call('energy.claimDaily'); },
          deposit: function () { return call('energy.deposit', {}, 0); },
          requestPayment: function (orderToken) { return call('energy.requestPayment', { orderToken: orderToken }, 0); },
          confirmStake: function (opts) { return call('energy.confirmStake', opts, 0); }
        },
        share: {
          invite: function (opts) { return call('share.invite', opts, 0); },
          onInvite: function (cb) { (listeners['share.invite'] = listeners['share.invite'] || []).push(cb); }
        },
        debug: { log: function (message) { fire('debug.log', { message: String(message) }); } }
      };
    })();
    """#

    static let script = #"""
    (function () {
      'use strict';
      var logEl = document.getElementById('log');
      function log(label, value) {
        var text = typeof value === 'string' ? value : JSON.stringify(value);
        logEl.textContent = '[' + new Date().toLocaleTimeString() + '] ' + label + (value === undefined ? '' : ' → ' + text) + '\n' + logEl.textContent;
        nl.debug.log(label + (value === undefined ? '' : ' ' + text));
      }
      function run(label, promise) {
        promise.then(function (r) { log(label, r === undefined ? 'ok' : r); }, function (e) { log(label + ' ✗', e); });
      }

      // P0 checks: what a page on nlgame:// may use.
      function checks() {
        var rows = [];
        function row(name, ok, detail) { rows.push('<div class="' + (ok ? 'ok' : 'bad') + '">' + (ok ? '✓ ' : '✗ ') + name + (detail ? ' — ' + detail : '') + '</div>'); render(); }
        function render() { document.getElementById('checks').innerHTML = rows.join(''); }
        row('origin', true, location.origin + ' (' + location.protocol + ')');
        row('isSecureContext', window.isSecureContext === true, String(window.isSecureContext));
        row('__NL_NATIVE__', !!window.__NL_NATIVE__, JSON.stringify(window.__NL_NATIVE__ || null));
        var AC = window.AudioContext || window.webkitAudioContext;
        row('Web Audio', !!AC);
        row('WebSocket', typeof WebSocket === 'function');
        row('WebGL', !!document.createElement('canvas').getContext('webgl'));
        try { localStorage.setItem('nl.probe', '1'); row('localStorage', localStorage.getItem('nl.probe') === '1', 'visits=' + (+(localStorage.getItem('nl.visits') || 0) + 1)); localStorage.setItem('nl.visits', +(localStorage.getItem('nl.visits') || 0) + 1); }
        catch (e) { row('localStorage', false, String(e)); }
        try {
          var req = indexedDB.open('nl-probe', 1);
          req.onsuccess = function () { row('IndexedDB', true); req.result.close(); };
          req.onerror = function () { row('IndexedDB', false, String(req.error)); };
        } catch (e) { row('IndexedDB', false, String(e)); }
        fetch('manifest.json').then(function (r) { return r.json(); })
          .then(function (m) { row('fetch(relative)', m.id === 'nl-test-game', 'manifest ' + m.version); },
                function (e) { row('fetch(relative)', false, String(e)); });
        try { new Function('return 1'); row('eval blocked by CSP', false, 'eval allowed'); }
        catch (e) { row('eval blocked by CSP', true); }
      }

      // A tiny board: tap to drop a stone, with a sound and a tap.
      var canvas = document.getElementById('board');
      var ctx = canvas.getContext('2d');
      var stones = [], turn = 0;
      function resize() {
        var ratio = window.devicePixelRatio || 1;
        canvas.width = canvas.clientWidth * ratio; canvas.height = canvas.clientHeight * ratio;
        ctx.setTransform(ratio, 0, 0, ratio, 0, 0); draw();
      }
      function draw() {
        var w = canvas.clientWidth, h = canvas.clientHeight, n = 9, cell = Math.min(w, h) / (n + 1);
        var ox = (w - cell * (n - 1)) / 2, oy = (h - cell * (n - 1)) / 2;
        ctx.clearRect(0, 0, w, h);
        ctx.strokeStyle = 'rgba(255,255,255,.35)';
        for (var i = 0; i < n; i++) {
          ctx.beginPath(); ctx.moveTo(ox, oy + i * cell); ctx.lineTo(ox + (n - 1) * cell, oy + i * cell); ctx.stroke();
          ctx.beginPath(); ctx.moveTo(ox + i * cell, oy); ctx.lineTo(ox + i * cell, oy + (n - 1) * cell); ctx.stroke();
        }
        stones.forEach(function (s) {
          ctx.beginPath(); ctx.arc(ox + s.x * cell, oy + s.y * cell, cell * 0.4, 0, Math.PI * 2);
          ctx.fillStyle = s.c ? '#f4f4f4' : '#111'; ctx.fill();
        });
        canvas._grid = { ox: ox, oy: oy, cell: cell, n: n };
      }
      canvas.addEventListener('pointerdown', function (e) {
        var g = canvas._grid, r = canvas.getBoundingClientRect();
        var x = Math.round((e.clientX - r.left - g.ox) / g.cell), y = Math.round((e.clientY - r.top - g.oy) / g.cell);
        if (x < 0 || y < 0 || x >= g.n || y >= g.n || stones.some(function (s) { return s.x === x && s.y === y; })) {
          nl.haptics.notify('error'); return;
        }
        stones.push({ x: x, y: y, c: turn }); turn = 1 - turn; draw();
        nl.audio.play('sfx/click'); nl.haptics.impact('light');
      });
      window.addEventListener('resize', resize);
      if (window.ResizeObserver) new ResizeObserver(resize).observe(canvas);

      var guard = false, bgm = false;
      var actions = [
        ['音效', function () { nl.audio.play('sfx/deal', { volume: 0.9 }); log('audio.play'); }],
        ['BGM', function () { bgm = !bgm; if (bgm) nl.audio.bgm.play('bgm/loop', { volume: 0.6, fadeMs: 600 }); else nl.audio.bgm.stop(); log('bgm', bgm); }],
        ['震动', function () { nl.haptics.impact('heavy'); log('haptics.impact'); }],
        ['用户', function () { run('auth.getUser', nl.auth.getUser()); }],
        ['Token', function () { run('auth.getToken', nl.auth.getToken()); }],
        ['钱包', function () { run('energy.getWallet', nl.energy.getWallet()); }],
        ['领取', function () { run('energy.claimDaily', nl.energy.claimDaily()); }],
        ['兑入', function () { run('energy.deposit', nl.energy.deposit()); }],
        ['门票', function () { run('energy.requestPayment', nl.energy.requestPayment('ticket:50')); }],
        ['入座', function () { run('energy.confirmStake', nl.energy.confirmStake({ base: 10, cap: 160, title: '初级场' })); }],
        ['分享', function () { run('share.invite', nl.share.invite({ title: '来下一盘', text: '容器测试', roomCode: 'ABC123' })); }],
        ['Toast', function () { nl.ui.toast('来自游戏的提示'); log('ui.toast'); }],
        ['胶囊', function () { run('ui.getCapsuleRect', nl.ui.getCapsuleRect()); }],
        ['系统', function () { run('system.getInfo', nl.system.getInfo()); }],
        ['对局中', function () { guard = !guard; nl.lifecycle.setExitGuard(guard, guard ? '对局进行中，退出将由系统托管出牌' : undefined); log('exitGuard', guard); }],
        ['退出', function () { nl.exit(); }]
      ];
      var bar = document.getElementById('buttons');
      actions.forEach(function (a) {
        var b = document.createElement('button'); b.textContent = a[0];
        b.addEventListener('click', a[1]); bar.appendChild(b);
      });

      nl.share.onInvite(function (d) { log('event share.invite', d); });
      log('launch', location.search || '(none)');
      ['pause', 'resume', 'memoryWarning'].forEach(function (evt) {
        nl.lifecycle.on(evt, function (data) { log('event ' + evt, data); });
      });

      // Fake a load so the native progress bar moves, then ready().
      checks();
      resize();
      var p = 0;
      var timer = setInterval(function () {
        p += 0.2; nl.setLoadingProgress(Math.min(p, 1));
        if (p >= 1) {
          clearInterval(timer);
          nl.audio.preload(['sfx/click', 'sfx/deal']).then(function () { log('preloaded'); }, function (e) { log('preload ✗', e); });
          nl.ready();
          log('ready, platform ' + nl.platform);
        }
      }, 150);
    })();
    """#

    /// A short sine tone as 16-bit mono WAV, so the package has real audio
    /// without shipping a binary file.
    static func tone(frequency: Double, seconds: Double, volume: Double = 0.5) -> Data {
        let rate = 44_100
        let count = Int(Double(rate) * seconds)
        var samples = Data(capacity: count * 2)
        for index in 0..<count {
            let t = Double(index) / Double(rate)
            // Short fade in and out so it doesn't click.
            let envelope = min(1, t / 0.01, (seconds - t) / 0.02)
            let value = Int16(max(-1, min(1, sin(2 * .pi * frequency * t) * volume * envelope)) * Double(Int16.max))
            withUnsafeBytes(of: value.littleEndian) { samples.append(contentsOf: $0) }
        }
        var data = Data()
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(Data("RIFF".utf8)); append32(UInt32(36 + samples.count)); data.append(Data("WAVE".utf8))
        data.append(Data("fmt ".utf8)); append32(16); append16(1); append16(1)
        append32(UInt32(rate)); append32(UInt32(rate * 2)); append16(2); append16(16)
        data.append(Data("data".utf8)); append32(UInt32(samples.count)); data.append(samples)
        return data
    }
}
#endif
