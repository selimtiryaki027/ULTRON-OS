/* ULTRON — doğrudan Gemini Live bağlantısı (APK)
   ─────────────────────────────────────────────────
   APK'da sunucu yoktur. app.js, sunucuyla konuşuyormuş gibi bu "soket"le konuşur;
   DirectSocket aynı mesajları (ses, log, ready, turn_complete…) üretir ve
   arkada kullanıcının kendi API anahtarıyla doğrudan Google'a bağlanır.

   app.js → DirectSocket   : [0x01 + PCM16@16k] ses, [0x02 + JPEG] kamera, {"type":"text"}
   DirectSocket → app.js   : ArrayBuffer (PCM16@24k ses) ve JSON metin mesajları
*/
(function () {
  "use strict";

  const LIVE_MODEL = "models/gemini-2.5-flash-native-audio-latest";
  const API_VERSION = "v1alpha";            // masaüstü/sunucu sürümüyle aynı
  const VOICE = "Charon";
  const WS_BASE =
    "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage." +
    API_VERSION + ".GenerativeService.BidiGenerateContent";
  const MODELS_URL = "https://generativelanguage.googleapis.com/v1beta/models";
  const SETUP_TIMEOUT_MS = 20000;

  const FALLBACK_PROMPT =
    "Sen ULTRON'sun — kişisel AI asistanı. Türkçe konuş. " +
    "Kısa ve net yanıtlar ver. Araçları kullanarak görevleri tamamla.";

  const APP_CONTEXT =
    "\n\n[MOBİL UYGULAMA]\n" +
    "Kullanıcı sana telefonundaki ULTRON uygulamasından bağlanıyor. " +
    "Bu sürümde bir bilgisayarı kontrol EDEMEZSİN: uygulama açma, shell, " +
    "takvim, ekran gibi araçlar YOK. Sohbet edebilir, kullanıcının " +
    "kamerasıyla görebilir (toggle_webcam), hava durumu verebilir ve " +
    "güncel/bilinmeyen konularda Google araması ile SESSİZCE araştırma " +
    "yapabilirsin; araştırırken hiçbir uygulama veya tarayıcı AÇMA, " +
    "sonucu doğrudan sesli olarak özetle. " +
    "Biri senden bilgisayar kontrolü isterse, bunun yalnızca masaüstü " +
    "ULTRON sürümünde olduğunu kibarca söyle.";

  const TOOL_DECLARATIONS = [
    {
      name: "get_weather",
      description:
        "Anlik hava durumunu ozetler. Konum verilmezse kullanicinin " +
        "BULUNDUGU sehir otomatik tespit edilir. " +
        "Kullanici hava durumunu, sicakligi veya yagmur durumunu sordugunda kullan.",
      parameters: {
        type: "OBJECT",
        properties: {
          location: {
            type: "STRING",
            description: "Sehir veya konum. Bos birakilirsa kullanicinin bulundugu sehir kullanilir.",
          },
        },
      },
    },
    {
      name: "toggle_webcam",
      description:
        "Gerçek zamanlı webcam akışını başlatır veya durdurur. " +
        "Akış aktifken model sürekli kamera görüntüsü alır — 'bak', 'gör', 'göster', " +
        "'kameraya bak', 'önümdekileri anlat', 'ne görüyorsun' gibi komutlarda 'start' kullan. " +
        "'kamerayı kapat', 'artık bakma' gibi durumlarda 'stop' kullan.",
      parameters: {
        type: "OBJECT",
        properties: {
          action: {
            type: "STRING",
            description: "start — akışı başlat  |  stop — akışı durdur",
          },
        },
        required: ["action"],
      },
    },
  ];

  // ── Yardımcılar ──────────────────────────────────────────────────────────
  function bytesToB64(u8) {
    let bin = "";
    const CH = 0x8000;
    for (let i = 0; i < u8.length; i += CH) {
      bin += String.fromCharCode.apply(null, u8.subarray(i, i + CH));
    }
    return btoa(bin);
  }

  function b64ToBuffer(b64) {
    const bin = atob(b64);
    const u8 = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) u8[i] = bin.charCodeAt(i);
    return u8.buffer;
  }

  async function fetchWithTimeout(url, ms) {
    const ctl = new AbortController();
    const t = setTimeout(() => ctl.abort(), ms);
    try {
      return await fetch(url, { signal: ctl.signal });
    } finally {
      clearTimeout(t);
    }
  }

  async function loadPrompt() {
    try {
      const r = await fetch("/static/prompt.txt", { cache: "no-store" });
      if (!r.ok) throw new Error("prompt " + r.status);
      const t = (await r.text()).trim();
      return t || FALLBACK_PROMPT;
    } catch (e) {
      return FALLBACK_PROMPT;
    }
  }

  function nowText() {
    try {
      return new Date().toLocaleString("tr-TR", {
        weekday: "long", day: "2-digit", month: "long", year: "numeric",
        hour: "2-digit", minute: "2-digit",
      });
    } catch (e) {
      return new Date().toString();
    }
  }

  // ── Araç: hava durumu (wttr.in — masaüstü sürümüyle aynı kaynak ve çıktı biçimi) ──
  async function getWeatherSummary(location) {
    const target = String(location || "").trim();
    const url = (target
      ? "https://wttr.in/" + encodeURIComponent(target)
      : "https://wttr.in/") + "?format=j1";

    let payload;
    try {
      const r = await fetchWithTimeout(url, 12000);
      if (!r.ok) throw new Error("http " + r.status);
      payload = await r.json();
    } catch (e) {
      return target
        ? target + " icin hava durumu bilgisi su anda alinamadi."
        : "Hava durumu bilgisi şu anda alınamadı.";
    }

    const first = (a) => (Array.isArray(a) && a.length ? a[0] : {});
    const area = first(payload.nearest_area);
    const areaName = String(first(area.areaName).value || "").trim();
    const region = String(first(area.region).value || "").trim();
    const detected = region || areaName;

    const city = target || detected;
    const cur = first(payload.current_condition);
    const temp = cur.temp_C;
    const feels = cur.FeelsLikeC;
    const desc = String(first(cur.weatherDesc).value || "");
    const hum = cur.humidity;

    const parts = [];
    if (temp) parts.push(temp + " derece");
    if (desc) parts.push(desc.toLowerCase());
    if (feels && feels !== temp) parts.push("hissedilen " + feels + " derece");
    if (hum) parts.push("nem yüzde " + hum);
    if (!parts.length) return "Hava durumu bilgisi şu anda alınamadı.";

    return (city || "Bulunduğun konum") + " için hava durumu: " + parts.join(", ") + ".";
  }

  // ── DirectSocket ─────────────────────────────────────────────────────────
  class DirectSocket {
    constructor(apiKey) {
      this.readyState = 0;            // 0 bağlanıyor · 1 hazır · 3 kapalı (WebSocket ile aynı)
      this.binaryType = "arraybuffer";
      this.onopen = null;
      this.onmessage = null;
      this.onclose = null;
      this.onerror = null;

      this._key = String(apiKey || "").trim();
      this._ws = null;
      this._everOpened = false;       // Google'a TCP/WS bağlantısı kuruldu mu
      this._setupDone = false;
      this._closed = false;
      this._inBuf = [];
      this._outBuf = [];
      this._setupTimer = null;

      if (!this._key) {
        setTimeout(() => {
          this._emit({ type: "error", text: "API anahtarı boş." });
          this._finish(4000, "empty key");
        }, 0);
        return;
      }
      this._start();
    }

    // app.js → Gemini
    send(data) {
      if (this.readyState !== 1 || !this._ws || this._ws.readyState !== 1) return;

      if (typeof data === "string") {
        let obj;
        try { obj = JSON.parse(data); } catch (e) { return; }
        const text = obj && obj.type === "text" ? String(obj.text || "").trim() : "";
        if (text) {
          this._sendJson({
            clientContent: {
              turns: [{ role: "user", parts: [{ text }] }],
              turnComplete: true,
            },
          });
        }
        return;
      }

      const u8 = data instanceof ArrayBuffer
        ? new Uint8Array(data)
        : new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
      if (!u8.length) return;
      const kind = u8[0];
      const payload = u8.subarray(1);
      if (kind === 0x01) {            // mikrofon PCM16 @16k
        this._sendJson({
          realtimeInput: { audio: { data: bytesToB64(payload), mimeType: "audio/pcm;rate=16000" } },
        });
      } else if (kind === 0x02) {     // kamera JPEG karesi
        this._sendJson({
          realtimeInput: { video: { data: bytesToB64(payload), mimeType: "image/jpeg" } },
        });
      }
    }

    close() {
      if (this._closed) return;
      try { if (this._ws) this._ws.close(1000, "client"); } catch (e) {}
      this._finish(1000, "client");
    }

    // ── iç işleyiş ──
    _emit(obj) {
      if (this.onmessage) this.onmessage({ data: JSON.stringify(obj) });
    }

    _sendJson(obj) {
      try { this._ws.send(JSON.stringify(obj)); } catch (e) {}
    }

    _finish(code, reason) {
      if (this._closed) return;
      this._closed = true;
      this.readyState = 3;
      clearTimeout(this._setupTimer);
      if (this.onclose) this.onclose({ code, reason: reason || "" });
    }

    _redact(s) {
      let out = String(s || "");
      if (this._key) out = out.split(this._key).join("***");
      return out.replace(/\s+/g, " ").trim().slice(0, 220);
    }

    async _start() {
      const prompt = await loadPrompt();
      if (this._closed) return;

      const url = WS_BASE + "?key=" + encodeURIComponent(this._key);
      let ws;
      try {
        ws = new WebSocket(url);
      } catch (e) {
        this._emit({ type: "error", text: "Bağlantı hatası. Tekrar denenecek." });
        this._finish(1006, "ctor");
        return;
      }
      ws.binaryType = "arraybuffer";
      this._ws = ws;

      ws.onopen = () => {
        this._everOpened = true;
        this._sendJson({
          setup: {
            model: LIVE_MODEL,
            generationConfig: {
              responseModalities: ["AUDIO"],
              speechConfig: { voiceConfig: { prebuiltVoiceConfig: { voiceName: VOICE } } },
            },
            systemInstruction: {
              parts: [{ text: "[ŞU ANKİ ZAMAN]\n" + nowText() + "\n\n" + prompt + APP_CONTEXT }],
            },
            tools: [{ googleSearch: {} }, { functionDeclarations: TOOL_DECLARATIONS }],
            inputAudioTranscription: {},
            outputAudioTranscription: {},
          },
        });
        this._setupTimer = setTimeout(() => {
          if (this._setupDone || this._closed) return;
          this._emit({ type: "error", text: "Bağlantı zaman aşımına uğradı. Tekrar denenecek." });
          try { ws.close(); } catch (e) {}
          this._finish(1006, "setup timeout");
        }, SETUP_TIMEOUT_MS);
      };

      ws.onmessage = (ev) => this._handle(ev.data);

      ws.onerror = () => { /* ayrıntı onclose'ta işlenir */ };

      ws.onclose = (ev) => this._onGeminiClose(ev);
    }

    async _onGeminiClose(ev) {
      if (this._closed) return;
      const code = ev && ev.code ? ev.code : 1006;
      const reason = this._redact(ev && ev.reason);
      // Not: tek başına "invalid" anahtar hatası sayılmaz ("invalid argument" başka bir sorundur)
      const keyRe = /api key|api_key|not valid|permission|unauthenticated|\b401\b|\b403\b|expired|leaked/i;

      // Hiç açılamadı (reason yok): anahtar mı yanlış, internet mi yok? REST ile ayırt et
      if (!this._everOpened && !reason) {
        const bad = await this._keyLooksInvalid();
        if (this._closed) return;
        if (bad === true) {
          this._emit({ type: "error", text: "API anahtarı geçersiz görünüyor. Kontrol et." });
        } else if (bad === false) {
          this._emit({ type: "error", text: "Bağlantı kurulamadı. Tekrar denenecek." });
        }
        // bad === null → internet yok: sessizce yeniden denenir
        this._finish(code, reason);
        return;
      }

      if (code !== 1000) {
        if (keyRe.test(reason)) {
          this._emit({ type: "error", text: "API anahtarı geçersiz görünüyor. Kontrol et. — " + reason });
        } else {
          // Gerçek nedeni göster (ör. kota aşıldı); ardından otomatik yeniden denenir
          this._emit({
            type: "error",
            text: "Bağlantı hatası. Tekrar denenecek." + (reason ? " — " + reason : " (" + code + ")"),
          });
        }
      }
      this._finish(code, reason);
    }

    // true: anahtar geçersiz · false: geçerli · null: ulaşılamadı (ağ yok)
    async _keyLooksInvalid() {
      try {
        const r = await fetchWithTimeout(
          MODELS_URL + "?pageSize=1&key=" + encodeURIComponent(this._key), 10000);
        if (r.status === 401 || r.status === 403) return true;
        if (r.status === 400) {
          const t = await r.text().catch(() => "");
          return /api key|API_KEY_INVALID/i.test(t);
        }
        return false;
      } catch (e) {
        return null;
      }
    }

    // Gemini → app.js
    _handle(raw) {
      let text;
      try {
        text = typeof raw === "string" ? raw : new TextDecoder().decode(raw);
      } catch (e) { return; }
      let msg;
      try { msg = JSON.parse(text); } catch (e) { return; }

      if (msg.setupComplete !== undefined && !this._setupDone) {
        this._setupDone = true;
        clearTimeout(this._setupTimer);
        this.readyState = 1;
        if (this.onopen) this.onopen({});
        this._emit({ type: "ready" });
        this._emit({ type: "agent_status", connected: false });
        return;
      }

      const sc = msg.serverContent;
      if (sc) {
        if (sc.interrupted) this._emit({ type: "interrupt" });

        const parts = sc.modelTurn && sc.modelTurn.parts;
        if (Array.isArray(parts)) {
          for (const p of parts) {
            const d = p && p.inlineData;
            if (d && d.data && (!d.mimeType || /^audio\//i.test(d.mimeType)) && this.onmessage) {
              this.onmessage({ data: b64ToBuffer(d.data) });
            }
          }
        }

        if (sc.outputTranscription && sc.outputTranscription.text) {
          this._outBuf.push(String(sc.outputTranscription.text).trim());
        }
        if (sc.inputTranscription && sc.inputTranscription.text) {
          this._inBuf.push(String(sc.inputTranscription.text).trim());
        }
        if (sc.turnComplete) {
          const fullIn = this._inBuf.filter(Boolean).join(" ").trim();
          if (fullIn) this._emit({ type: "log", who: "user", text: fullIn });
          this._inBuf = [];
          const fullOut = this._outBuf.filter(Boolean).join(" ").trim();
          if (fullOut) this._emit({ type: "log", who: "jarvis", text: fullOut });
          this._outBuf = [];
          this._emit({ type: "turn_complete" });
        }
      }

      if (msg.toolCall && Array.isArray(msg.toolCall.functionCalls)) {
        this._runTools(msg.toolCall.functionCalls);
      }
    }

    async _runTools(calls) {
      const responses = [];
      for (const fc of calls) {
        const name = fc.name;
        const args = fc.args || {};
        this._emit({ type: "tool", name });
        let result;
        try {
          if (name === "get_weather") {
            result = await getWeatherSummary(args.location);
          } else if (name === "toggle_webcam") {
            const action = String(args.action || "start").trim().toLowerCase();
            this._emit({ type: "webcam", action });
            result = action === "start"
              ? "Webcam akışı başlatıldı — kamera açılıyor."
              : "Webcam akışı durduruldu.";
          } else {
            result = "Bu özellik mobil uygulamada yok — sadece bilgisayardaki masaüstü ULTRON bunu yapabilir.";
          }
        } catch (e) {
          result = "Araç çalıştırılamadı.";
        }
        responses.push({ id: fc.id, name, response: { result } });
      }
      if (!this._closed) this._sendJson({ toolResponse: { functionResponses: responses } });
    }
  }

  window.DirectSocket = DirectSocket;
})();
