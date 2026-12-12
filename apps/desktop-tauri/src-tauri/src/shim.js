// Injected into the webview before the renderer loads. Provides the same
// `window.remoti` bridge the Electron preload exposes (apps/desktop/electron/
// preload.ts), backed by Tauri commands and a JS-owned video channel, so the
// React renderer runs unchanged.
(function () {
  'use strict';

  function diag(msg) {
    if (!window.__TAURI_INTERNALS__) return;
    void window.__TAURI_INTERNALS__.invoke('shell_trace', { payload: { stage: String(msg) } }).catch(function () {});
  }

  function internals() {
    var t = window.__TAURI_INTERNALS__;
    if (!t || typeof t.invoke !== 'function') throw new Error('Tauri IPC is unavailable');
    return t;
  }

  function invoke(cmd, args) {
    return internals().invoke(cmd, args);
  }

  var sleep = function (ms) {
    return new Promise(function (resolve) {
      setTimeout(resolve, ms);
    });
  };

  // ---- events -------------------------------------------------------------
  var listeners = new Set();
  var listening = null;
  var replayed = false;

  function emit(event) {
    listeners.forEach(function (fn) {
      try {
        fn(event);
      } catch (err) {
        console.error('remoti event handler failed', err);
      }
    });
  }

  function whenEventsReady() {
    if (!listening) {
      listening = (async function () {
        // The event API arrives with Tauri's own init script; wait for it.
        for (var i = 0; i < 400; i++) {
          var tauri = window.__TAURI__;
          if (tauri && tauri.event && typeof tauri.event.listen === 'function') {
            await tauri.event.listen('remoti:event', function (e) {
              emit(e.payload);
            });
            return;
          }
          await sleep(10);
        }
        throw new Error('Tauri event API never became available');
      })();
    }
    return listening;
  }

  // ---- video channel ------------------------------------------------------
  // The renderer expects a MessagePort handed over through window.postMessage,
  // exactly like the Electron preload does. The port is created here in JS; the
  // shell side posts packets into it and the renderer acks each one after it has
  // been handed to the decoder, which paces the pulls.
  var channel = new MessageChannel();
  var shellPort = channel.port1;
  var ackWaiter = null;
  var delivered = 0;

  shellPort.onmessage = function () {
    var waiter = ackWaiter;
    ackWaiter = null;
    if (waiter) waiter();
  };
  shellPort.start();

  function waitForAck(timeoutMs) {
    return new Promise(function (resolve) {
      var settled = false;
      var timer = setTimeout(function () {
        if (settled) return;
        settled = true;
        if (ackWaiter === finish) ackWaiter = null;
        resolve();
      }, timeoutMs);
      function finish() {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        resolve();
      }
      ackWaiter = finish;
    });
  }

  async function pump() {
    for (;;) {
      var body;
      try {
        body = await invoke('pull_video');
      } catch (err) {
        console.warn('video pull failed', err);
        await sleep(500);
        continue;
      }
      if (!body || body.byteLength < 16) {
        await sleep(120);
        continue;
      }
      var view = new DataView(body);
      delivered++;
      shellPort.postMessage({
        seq: view.getUint32(8, true),
        ptsUs: Number(view.getBigUint64(0, true)),
        keyframe: (view.getUint8(12) & 1) === 1,
        data: new Uint8Array(body, 16),
      });
      await waitForAck(2000);
    }
  }

  // ---- bridge -------------------------------------------------------------
  var bridge = {
    send: function (command) {
      void invoke('send_command', { cmd: command }).catch(function (err) {
        console.error('command rejected', err);
      });
    },
    onEvent: function (listener) {
      listeners.add(listener);
      whenEventsReady()
        .then(async function () {
          if (replayed) return;
          replayed = true;
          var initial = await invoke('shell_ready');
          bridge.platform = initial.platform;
          (initial.events || []).forEach(emit);
        })
        .catch(function (err) {
          console.error('shell initialisation failed', err);
        });
      return function () {
        listeners.delete(listener);
      };
    },
    openPrivacySettings: function (kind) {
      void invoke('open_privacy', { kind: kind }).catch(function () {});
    },
    getSignalingSettings: function () {
      return invoke('get_settings');
    },
    setSignalingUrl: function (url) {
      return invoke('set_signaling', { url: url });
    },
    platform: /Mac/i.test(navigator.userAgent) ? 'darwin' : /Win/i.test(navigator.userAgent) ? 'win32' : 'linux',
  };

  window.remoti = bridge;

  // Module scripts run before DOMContentLoaded, so the renderer's `message`
  // listener is installed by the time this fires.
  window.addEventListener('DOMContentLoaded', function () {
      startSelfTestIfConfigured();
    window.postMessage({ type: 'remoti:video-port' }, '*', [channel.port2]);
  });

  pump().catch(function (err) {
    console.error('video pump stopped', err);
  });

  window.addEventListener('error', function (e) {
    if (window.__FREK_SELFTEST) diag('page-error ' + (e && e.message));
  });

  function trace(stage, extra) {
    return invoke('shell_trace', {
      stage: stage,
      href: location.href,
      tauri: !!window.__TAURI__,
      internals: !!window.__TAURI_INTERNALS__,
      readyState: document.readyState,
      extra: extra === undefined ? null : String(extra),
    });
  }

  // ---- dev self check -----------------------------------------------------
  // With FREK_SELFTEST_ID / FREK_SELFTEST_PASSWORD set, drive a real viewer
  // session through the same bridge the UI uses and report what the canvas
  // actually rasterised. Dev builds only; the Rust side only injects the config
  // when `debug_assertions` is on.
  function startSelfTestIfConfigured() {
    var cfg = window.__FREK_SELFTEST;
    if (!cfg || !cfg.deviceId) return;
    runSelfTest(cfg).catch(function (err) {
      diag('selftest-failed msg=' + String((err && err.message) || err));
      void invoke('selftest_report', { payload: { fatal: String(err && (err.stack || err)) } });
    });
  }

  async function runSelfTest(cfg) {
    diag('selftest-start');
    var report = { startedAt: new Date().toISOString(), events: [], delivered: 0, paint: null };
    listeners.add(function (ev) {
      report.events.push(ev.state ? ev.type + ':' + ev.state : ev.type);
    });
    for (var i = 0; i < 200 && !document.querySelector('.app'); i++) await sleep(50);
    report.mountMs = i * 50;
    diag('selftest-mounted app=' + !!document.querySelector('.app') + ' in ' + report.mountMs + 'ms');
    report.domBefore = (document.body.innerText || '').slice(0, 400);

    for (var j = 0; j < 300 && report.events.indexOf('ready') === -1; j++) await sleep(50);
    report.agentReady = report.events.indexOf('ready') !== -1;

    diag('agentReady=' + report.agentReady + ' events=' + report.events.join(','));
    bridge.send({ type: 'viewer.connect', deviceId: cfg.deviceId, password: cfg.password, codecs: ['h264'] });

    var canvas = null;
    for (var k = 0; k < 200; k++) {
      canvas = document.querySelector('canvas.remote-canvas');
      if (canvas && canvas.width > 0) break;
      await sleep(50);
    }
    diag('canvas=' + (canvas ? canvas.width + 'x' + canvas.height : 'none'));
    for (var m = 0; m < 600; m++) {
      if (report.paint && report.paint.colors > 4) break;
      await sleep(50);
      if (!canvas) continue;
      report.paint = sampleCanvas(canvas);
    }
    report.tieFirstFrame = null;
    var firstFrameAt = null;
    for (var s0 = 0; s0 < 40 && !firstFrameAt; s0++) {
      if (delivered > 0) firstFrameAt = Math.round(performance.now());
      else await sleep(50);
    }
    report.firstFrameMs = firstFrameAt;
    var streamStart = delivered;
    await sleep(3000);
    report.delivered = delivered;
    report.stream = { seconds: 3, frames: delivered - streamStart, fps: +((delivered - streamStart) / 3).toFixed(1) };
    report.domAfter = (document.body.innerText || '').slice(0, 400);
    report.canvasSize = canvas ? { width: canvas.width, height: canvas.height } : null;
    var png = null;
    try {
      png = canvas ? canvas.toDataURL('image/png') : null;
    } catch (err) {
      report.pngError = String(err);
    }
    await invoke('selftest_report', { payload: report, png: png });
  }

  function sampleCanvas(canvas) {
    try {
      var ctx = canvas.getContext('2d');
      var data = ctx.getImageData(0, 0, canvas.width, canvas.height).data;
      var sum = 0;
      var nonBlack = 0;
      var colors = new Set();
      for (var i = 0; i < data.length; i += 4 * 37) {
        sum += data[i] + data[i + 1] + data[i + 2];
        if (data[i] + data[i + 1] + data[i + 2] > 24) nonBlack++;
        if (colors.size < 64) colors.add((data[i] << 16) | (data[i + 1] << 8) | data[i + 2]);
      }
      var n = Math.ceil(data.length / (4 * 37));
      return { mean: Math.round(sum / (3 * n)), nonBlackRatio: +(nonBlack / n).toFixed(3), colors: colors.size };
    } catch (err) {
      return { error: String(err) };
    }
  }
})();
