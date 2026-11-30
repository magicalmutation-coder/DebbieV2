/* assets\embed.js
 *
 * Loaded by a feature page that can also be shown inside the dashboard's pane.
 * In a pane the page is an <iframe>, so it has no history of its own and its
 * "back to poweragent" link would load the dashboard inside itself. Marking the
 * document lets theme.css hide that link; nothing else about the page changes.
 *
 * It is also where an app offers its own ready-made subscription. The catalogue
 * lives in modules\subscriptions (each entry names the app it belongs to), so a
 * page only has to load this file: the chip appears if the app has entries and the
 * Subscriptions module is enabled. Pressing it POSTs the catalogue entry to
 * /api/modules/subscriptions/save - the same route the Settings page uses, so
 * there is one way to create a subscription.
 */
(function () {
    var embedded = false;
    try { embedded = (window.self !== window.top); } catch (e) { embedded = true; }
    if (embedded) { document.documentElement.setAttribute('data-embedded', '1'); }
})();

(function () {
    'use strict';

    function appName() {
        // The app a page belongs to: a meta tag if the page says so, else the first
        // path segment (/weather), else the proxied mount (/api/py/weather/...).
        // A file name (foo.html) is not an app.
        try {
            var m = document.querySelector('meta[name="pa-app"]');
            if (m && m.getAttribute('content')) { return String(m.getAttribute('content')).trim().toLowerCase(); }
            var parts = String(location.pathname || '').replace(/^\/+|\/+$/g, '').split('/');
            if (parts[0] === 'api' && parts[1] === 'py' && parts[2]) { return parts[2].toLowerCase(); }
            var first = (parts[0] || '').toLowerCase();
            if (!first || first.indexOf('.') >= 0) { return ''; }
            return first;
        } catch (e) { return ''; }
    }

    function css() {
        if (document.getElementById('pa-sub-css')) { return; }
        var s = document.createElement('style');
        s.id = 'pa-sub-css';
        s.textContent =
            '#pa-sub{position:fixed;right:14px;bottom:14px;z-index:2147483000;display:flex;flex-direction:column;gap:6px;' +
            'font:12px/1.35 system-ui,-apple-system,Segoe UI,sans-serif;max-width:min(320px,calc(100vw - 28px))}' +
            '#pa-sub .pa-s{display:flex;align-items:center;gap:8px;padding:7px 10px;border-radius:10px;' +
            'background:var(--panel,#0b1020);border:1px solid var(--line,#263149);color:var(--txt,#e7ecf5);' +
            'box-shadow:0 6px 22px rgba(0,0,0,.35)}' +
            '#pa-sub .pa-s b{font-weight:600}' +
            '#pa-sub .pa-s span{opacity:.65}' +
            '#pa-sub button{font:inherit;cursor:pointer;border-radius:7px;padding:3px 9px;border:1px solid var(--line,#263149);' +
            'background:rgba(255,255,255,.06);color:inherit}' +
            '#pa-sub button[disabled]{opacity:.55;cursor:default}' +
            '#pa-sub button.pa-primary{background:var(--cyan,#39d0d8);border-color:transparent;color:#04121a;font-weight:600}';
        document.head.appendChild(s);
    }

    function chip(entry, subscribed) {
        var row = document.createElement('div');
        row.className = 'pa-s';
        var label = document.createElement('div');
        label.innerHTML = '<b></b> <span></span>';
        label.querySelector('b').textContent = entry.label || entry.id;
        label.querySelector('span').textContent = 'every ' + (entry.every_minutes >= 1440 ? 'day' : (entry.every_minutes + ' min')) +
            ' · ' + (entry.channel || 'whatsapp');
        var btn = document.createElement('button');
        btn.type = 'button';
        btn.textContent = subscribed ? 'subscribed' : 'subscribe';
        if (subscribed) { btn.disabled = true; } else { btn.className = 'pa-primary'; }
        btn.onclick = function () {
            btn.disabled = true;
            btn.textContent = 'saving...';
            var body = {
                id: entry.id, label: entry.label, prompt: entry.prompt,
                channel: entry.channel, every_minutes: entry.every_minutes, app: entry.app, enabled: true
            };
            fetch('/api/modules/subscriptions/save', {
                method: 'POST', headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify(body)
            }).then(function (r) { return r.json(); }).then(function (j) {
                if (j && j.ok) { btn.textContent = 'subscribed'; btn.className = ''; }
                else { btn.disabled = false; btn.textContent = 'subscribe'; label.title = (j && j.error) || 'could not save'; }
            }).catch(function () { btn.disabled = false; btn.textContent = 'subscribe'; });
        };
        row.appendChild(label);
        row.appendChild(btn);
        return row;
    }

    function boot() {
        var app = appName();
        if (!app || app === 'subscriptions') { return; }
        fetch('/api/modules/subscriptions/state', { headers: { 'Accept': 'application/json' } })
            .then(function (r) { return r.ok ? r.json() : null; })
            .then(function (state) {
                if (!state || !state.ok) { return; }
                var have = {};
                (state.subscriptions || []).forEach(function (s) { if (s && s.id) { have[s.id] = true; } });
                var mine = (state.catalogue || []).filter(function (c) {
                    return c && String(c.app || '').toLowerCase() === app;
                });
                if (!mine.length) { return; }
                css();
                var box = document.createElement('div');
                box.id = 'pa-sub';
                mine.forEach(function (c) { box.appendChild(chip(c, !!have[c.id])); });
                document.body.appendChild(box);
            })
            .catch(function () { });
    }

    if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', boot);
    } else {
        boot();
    }
})();
