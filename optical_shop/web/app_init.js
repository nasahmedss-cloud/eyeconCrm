// Point Flutter's printing/PdfPreview plugin to self-hosted pdf.js on Cloudflare edge
window.dartPdfJsBaseUrl = new URL('pdfjs/', document.baseURI).toString();

// Dismiss instant HTML splash once Flutter renders its first frame
window.addEventListener('flutter-first-frame', function () {
  var splash = document.getElementById('opti-splash');
  if (splash) {
    splash.classList.add('hidden');
    setTimeout(function () {
      if (splash.parentNode) splash.parentNode.removeChild(splash);
    }, 250);
  }
}, { once: true });

window.optiGetGoogleClientId = function () {
  var meta = document.querySelector('meta[name="google-signin-client_id"]');
  return meta ? (meta.getAttribute('content') || '').trim() : '';
};

window.optiGoogleSignIn = function (clientId) {
  return new Promise(function (resolve, reject) {
    if (!window.google || !window.google.accounts || !window.google.accounts.oauth2) {
      reject(new Error('Google Sign-In is still loading. Please wait a moment and try again.'));
      return;
    }
    var tokenClient = window.google.accounts.oauth2.initTokenClient({
      client_id: clientId,
      scope: 'openid email profile',
      callback: function (resp) {
        if (resp && resp.error) {
          if (resp.error === 'access_denied') {
            resolve('');
            return;
          }
          reject(new Error(resp.error_description || resp.error));
          return;
        }
        resolve(resp && resp.access_token ? resp.access_token : '');
      },
      error_callback: function (err) {
        if (err && (err.type === 'popup_closed' || err.type === 'access_denied')) {
          resolve('');
          return;
        }
        reject(new Error((err && err.message) || 'Google Sign-In popup was blocked or failed to open.'));
      }
    });
    tokenClient.requestAccessToken({ prompt: 'select_account' });
  });
};

// Lazy-load Cloudflare Turnstile ONLY when a siteKey is actually used
var _turnstileScriptLoaded = false;
function _ensureTurnstileScript() {
  if (_turnstileScriptLoaded || window.turnstile) return;
  _turnstileScriptLoaded = true;
  var s = document.createElement('script');
  s.src = 'https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit';
  s.async = true;
  s.defer = true;
  document.head.appendChild(s);
}

window.optiRenderTurnstile = function (container, siteKey, onSuccess, onExpired) {
  if (!siteKey) return;
  _ensureTurnstileScript();
  function tryRender() {
    if (window.turnstile && typeof window.turnstile.render === 'function') {
      window.turnstile.render(container, {
        sitekey: siteKey,
        theme: 'light',
        callback: function (token) { if (onSuccess) onSuccess(token); },
        'expired-callback': function () { if (onExpired) onExpired(); },
        'error-callback': function () { if (onExpired) onExpired(); },
      });
    } else {
      setTimeout(tryRender, 200);
    }
  }
  tryRender();
};
