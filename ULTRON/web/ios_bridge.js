/* ULTRON iOS köprüsü — WKWebView'a sayfa açılmadan ÖNCE enjekte edilir.
   Android'deki Java köprüsüyle (window.UltronApp) AYNI arayüzü sunar; böylece app.js
   iki platformda da değişmeden çalışır. İstekler Swift'e iletilir; sonuçlar Swift'ten
   window.__ultronScan / window.__ultronPair ile geri gelir. */
(function () {
  "use strict";
  function post(msg) {
    try { window.webkit.messageHandlers.ultron.postMessage(msg); } catch (e) {}
  }
  window.UltronApp = {
    platform: "ios",
    scanLan: function () { post({ cmd: "scanLan" }); },
    pair: function (host, port, code) {
      post({ cmd: "pair", host: String(host), port: Number(port), code: String(code) });
    }
  };
})();
