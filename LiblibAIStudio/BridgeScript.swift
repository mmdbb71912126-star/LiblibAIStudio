import Foundation

/// 注入到 WKWebView 的桥接脚本：
/// 1) 标记 window.__NATIVE_APP__，页面据此隐藏"中转服务"相关设置；
/// 2) 接管 window.fetch，把请求通过 messageHandler 交给原生 URLSession 发送（不受浏览器跨域 CORS 限制），
///    再把状态码与响应体（base64）回传给页面，模拟出 Response 对象。
enum BridgeScript {
    static let source = #"""
    (function () {
      if (window.__NATIVE_APP__) return;
      window.__NATIVE_APP__ = true;
      var pending = {};
      var seq = 0;

      function bytesToB64(u8) {
        var s = '';
        var chunk = 0x8000;
        for (var i = 0; i < u8.length; i += chunk) {
          s += String.fromCharCode.apply(null, u8.subarray(i, i + chunk));
        }
        return btoa(s);
      }
      function b64ToBytes(b64) {
        var bin = atob(b64 || '');
        var out = new Uint8Array(bin.length);
        for (var i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
        return out;
      }
      function makeResponse(p) {
        var bytes = b64ToBytes(p.body);
        var textCache = null;
        function text() {
          if (textCache === null) {
            try { textCache = new TextDecoder('utf-8').decode(bytes); } catch (e) { textCache = ''; }
          }
          return Promise.resolve(textCache);
        }
        return {
          ok: p.status >= 200 && p.status < 300,
          status: p.status,
          statusText: '',
          url: p.url || '',
          headers: {
            get: function (name) {
              if (!p.contentType) return null;
              return String(name).toLowerCase() === 'content-type' ? p.contentType : null;
            }
          },
          text: text,
          json: function () { return text().then(function (t) { return JSON.parse(t); }); },
          arrayBuffer: function () {
            return Promise.resolve(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength));
          }
        };
      }

      window.__nfResolve = function (id, payload) {
        var p = pending[id];
        if (!p) return;
        delete pending[id];
        if (!payload) { p.reject(new Error('native bridge: empty payload')); return; }
        if (payload.error) { p.reject(new Error(payload.error)); return; }
        if (!payload.status) { p.reject(new Error('network error')); return; }
        p.resolve(makeResponse(payload));
      };

      function collectHeaders(hs) {
        var out = {};
        if (!hs) return out;
        if (typeof hs.forEach === 'function') {
          hs.forEach(function (v, k) { out[k] = v; });
        } else if (Array.isArray(hs)) {
          hs.forEach(function (pair) { out[pair[0]] = pair[1]; });
        } else {
          for (var k in hs) { if (Object.prototype.hasOwnProperty.call(hs, k)) out[k] = hs[k]; }
        }
        return out;
      }

      function crlf() { return String.fromCharCode(13, 10); }

      function serializeBody(body, headers) {
        var enc = new TextEncoder();
        var ct = headers['Content-Type'] || headers['content-type'] || '';
        if (body === undefined || body === null) {
          return Promise.resolve({ bodyB64: '', contentType: ct });
        }
        if (typeof body === 'string') {
          return Promise.resolve({ bodyB64: bytesToB64(enc.encode(body)), contentType: ct || 'text/plain;charset=UTF-8' });
        }
        if (typeof FormData !== 'undefined' && body instanceof FormData) {
          var boundary = '----LiblibFormBoundary' + Math.random().toString(16).slice(2) + Date.now().toString(16);
          var parts = [];
          var chain = Promise.resolve();
          var NL = crlf();
          body.forEach(function (v, k) {
            chain = chain.then(function () {
              var head = '--' + boundary + NL + 'Content-Disposition: form-data; name="' + k + '"';
              if (typeof v === 'string') {
                parts.push(enc.encode(head + NL + NL + v + NL));
                return null;
              }
              var fname = (v && v.name) ? v.name : 'file';
              var ftype = (v && v.type) ? v.type : 'application/octet-stream';
              parts.push(enc.encode(head + '; filename="' + fname + '"' + NL + 'Content-Type: ' + ftype + NL + NL));
              if (v && typeof v.arrayBuffer === 'function') {
                return v.arrayBuffer().then(function (ab) {
                  parts.push(new Uint8Array(ab));
                  parts.push(enc.encode(NL));
                });
              }
              parts.push(enc.encode(NL));
              return null;
            });
          });
          return chain.then(function () {
            parts.push(enc.encode('--' + boundary + '--' + NL));
            var total = 0;
            for (var i = 0; i < parts.length; i++) total += parts[i].length;
            var out = new Uint8Array(total);
            var off = 0;
            for (var j = 0; j < parts.length; j++) { out.set(parts[j], off); off += parts[j].length; }
            return { bodyB64: bytesToB64(out), contentType: 'multipart/form-data; boundary=' + boundary };
          });
        }
        if (body instanceof ArrayBuffer) {
          return Promise.resolve({ bodyB64: bytesToB64(new Uint8Array(body)), contentType: ct });
        }
        if (ArrayBuffer.isView(body)) {
          return Promise.resolve({ bodyB64: bytesToB64(new Uint8Array(body.buffer, body.byteOffset, body.byteLength)), contentType: ct });
        }
        return Promise.resolve({ bodyB64: bytesToB64(enc.encode(String(body))), contentType: ct || 'text/plain;charset=UTF-8' });
      }

      window.fetch = function (input, init) {
        init = init || {};
        var url = typeof input === 'string' ? input : ((input && input.url) || String(input));
        var method = (init.method || (input && input.method) || 'GET').toUpperCase();
        var headers = collectHeaders(init.headers || (input && input.headers));
        var id = 'r' + (++seq);
        return new Promise(function (resolve, reject) {
          pending[id] = { resolve: resolve, reject: reject };
          var signal = init.signal;
          if (signal) {
            if (signal.aborted) {
              delete pending[id];
              var e0 = new Error('The operation was aborted.');
              e0.name = 'AbortError';
              reject(e0);
              return;
            }
            signal.addEventListener('abort', function () {
              if (!pending[id]) return;
              delete pending[id];
              try { window.webkit.messageHandlers.nativeFetch.postMessage({ id: id, abort: true }); } catch (e) {}
              var e1 = new Error('The operation was aborted.');
              e1.name = 'AbortError';
              reject(e1);
            });
          }
          serializeBody(init.body, headers).then(function (sb) {
            if (!pending[id]) return;
            if (sb.contentType) headers['Content-Type'] = sb.contentType;
            var msg = { id: id, url: url, method: method, headers: headers, bodyB64: sb.bodyB64 || '' };
            try {
              window.webkit.messageHandlers.nativeFetch.postMessage(msg);
            } catch (e) {
              delete pending[id];
              reject(new Error('native bridge unavailable: ' + ((e && e.message) || e)));
            }
          }).catch(function (err) {
            if (pending[id]) { delete pending[id]; reject(err); }
          });
        });
      };

      // 原生保存到相册：下载远程图片/视频并写入系统相册
      var savePending = {};
      var saveSeq = 0;
      window.__nativeSaveMedia = function (url, kind) {
        return new Promise(function (resolve, reject) {
          var id = 'sv' + (++saveSeq);
          savePending[id] = { resolve: resolve, reject: reject };
          try {
            window.webkit.messageHandlers.nativeSave.postMessage({ id: id, url: String(url || ''), kind: kind || 'image' });
          } catch (e) {
            delete savePending[id];
            reject(new Error('当前环境不支持保存到相册'));
          }
        });
      };
      window.__nsResolve = function (id, payload) {
        var p = savePending[id];
        if (!p) return;
        delete savePending[id];
        if (payload && payload.ok) { p.resolve(true); return; }
        p.reject(new Error((payload && payload.error) || '保存失败'));
      };
    })();
    """#
}
