
    (function () {
        'use strict';
        if (window.__rocketPasswords) { return; }
        var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.rocketPasswords;
        if (!bridge) { return; }
        function post(message) { try { bridge.postMessage(message); } catch (e) {} }

        // --- element bookkeeping: Swift only ever speaks in these ids ---------------
        var ids = new WeakMap();
        var elements = {};
        var nextId = 1;
        function idFor(el) {
            var id = ids.get(el);
            if (!id) { id = nextId++; ids.set(el, id); elements[id] = el; }
            return id;
        }
        // Only a field the user typed into (or Rocket filled) is worth offering to save;
        // a value the page pre-filled is not the user's password.
        var touched = new WeakSet();
        var filledByRocket = new WeakMap();
        // Kept apart from filledByRocket: a password Rocket GENERATED is one the vault
        // has never seen, so "Rocket filled this" must not be read as "already saved".
        var generatedByRocket = new WeakMap();
        var nativeValueSetter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;

        function isVisible(el) {
            if (!el || !el.isConnected || el.disabled) { return false; }
            var rect = el.getBoundingClientRect();
            if (rect.width < 2 || rect.height < 2) { return false; }
            var style = getComputedStyle(el);
            return style.visibility !== 'hidden' && style.display !== 'none' && style.opacity !== '0';
        }
        var textTypes = { text: true, email: true, tel: true, url: true };
        function isPasswordField(el) {
            return !!el && el.tagName === 'INPUT' && !el.readOnly
                && (el.getAttribute('type') || '').toLowerCase() === 'password' && isVisible(el);
        }
        function isUsernameCandidate(el) {
            if (!el || el.tagName !== 'INPUT') { return false; }
            var type = (el.getAttribute('type') || 'text').toLowerCase();
            if (!textTypes[type]) { return false; }
            var autocomplete = (el.getAttribute('autocomplete') || '').toLowerCase();
            // A one-time code or a card field is never a username.
            if (autocomplete.indexOf('one-time-code') >= 0 || autocomplete.indexOf('cc-') >= 0) { return false; }
            // Nor is a search box: Hugging Face's says "Search models, datasets, users…",
            // which reads as a username to the hint test below.
            if (isSearchField(el)) { return false; }
            return isVisible(el);
        }
        function isSearchField(el) {
            if (el.getAttribute('role') === 'searchbox' || el.closest('[role=search], search')) { return true; }
            if ((el.getAttribute('enterkeyhint') || '').toLowerCase() === 'search') { return true; }
            var hint = ((el.name || '') + ' ' + (el.id || '') + ' ' + (el.getAttribute('placeholder') || '')
                + ' ' + (el.getAttribute('aria-label') || '') + ' ' + (el.className || '')).toLowerCase();
            return el.name === 'q' || /search|query/.test(hint);
        }
        // Sign-up pages usually have ONE password box and no autocomplete hint, so the
        // two-box test alone missed most of them and "Use Strong Password" never showed.
        // Only the form itself and the page's own path count: a login page's "Sign up"
        // link must not turn it into a sign-up form.
        var signUpWords = /sign[ _-]?up|register|registration|create[ _-]?(an[ _-]?)?account|new[ _-]?account|join|get started|enroll/i;
        function looksLikeSignUp(group, form) {
            // A page that says current-password means it, and "confirm" in a box that
            // guards "Delete account" is no reason to offer a new password.
            if (group.some(function (p) { return /current-password/i.test(p.getAttribute('autocomplete') || ''); })) { return false; }
            var fieldHints = group.some(function (p) {
                return /new|create|confirm|choose|sign[ _-]?up|regist/i.test(
                    (p.name || '') + ' ' + (p.id || '') + ' ' + (p.getAttribute('placeholder') || '')
                    + ' ' + (p.getAttribute('aria-label') || ''));
            });
            if (fieldHints) { return true; }
            if (/\/(sign[_-]?up|register|join|create[_-]?account|registration)\b/i.test(location.pathname)) { return true; }
            if (!form) { return false; }
            if (signUpWords.test((form.getAttribute('action') || '') + ' ' + (form.id || '') + ' ' + (form.className || ''))) { return true; }
            return Array.prototype.some.call(form.querySelectorAll('button, input[type=submit]'), function (b) {
                return (b.type === 'submit' || b.tagName === 'INPUT') && signUpWords.test(b.textContent || b.value || '');
            });
        }
        function looksLikeUsername(el) {
            var autocomplete = (el.getAttribute('autocomplete') || '').toLowerCase();
            if (autocomplete === 'username' || autocomplete === 'email') { return true; }
            if ((el.getAttribute('type') || '').toLowerCase() === 'email') { return true; }
            var hint = ((el.name || '') + ' ' + (el.id || '') + ' ' + (el.getAttribute('placeholder') || '')
                + ' ' + (el.getAttribute('aria-label') || '')).toLowerCase();
            return /user|email|login|account|identifier|phone|mobile/.test(hint);
        }
        function precedes(a, b) { return !!(a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING); }
        function commonAncestor(a, b) {
            var node = a;
            while (node && !node.contains(b)) { node = node.parentElement; }
            return node || document.body;
        }

        // The username field for a password field: the closest preceding visible text
        // input in the same form, preferring one that announces itself as a username.
        function usernameFor(password) {
            var scope = password.form;
            if (!scope) {
                var node = password.parentElement;
                while (node && node !== document.body) {
                    if (Array.prototype.some.call(node.querySelectorAll('input'), isUsernameCandidate)) { scope = node; break; }
                    node = node.parentElement;
                }
                scope = scope || document.body;
            }
            var before = Array.prototype.filter.call(scope.querySelectorAll('input'), function (el) {
                return isUsernameCandidate(el) && precedes(el, password);
            });
            if (!before.length) { return null; }
            var announced = before.filter(looksLikeUsername);
            var pool = announced.length ? announced : before;
            return pool[pool.length - 1];
        }

        // One record per login form on the page.
        function analyze() {
            var passwords = Array.prototype.filter.call(document.querySelectorAll('input[type=password]'), isPasswordField);
            var records = [];
            var seenForms = [];
            passwords.forEach(function (password) {
                var form = password.form;
                if (form) {
                    if (seenForms.indexOf(form) >= 0) { return; }
                    seenForms.push(form);
                }
                var group = form ? passwords.filter(function (p) { return p.form === form; }) : [password];
                // Two password boxes, or an explicit new-password hint, means the user is
                // creating an account rather than signing in.
                var isSignUp = group.length >= 2 || group.some(function (p) {
                    // A token list: "section-signup new-password" is valid and must count.
                    return (p.getAttribute('autocomplete') || '').toLowerCase().split(/\s+/).indexOf('new-password') >= 0;
                }) || looksLikeSignUp(group, form);
                var user = usernameFor(group[0]);
                records.push({ form: form, password: group[0], passwords: group,
                               username: user, isSignUp: isSignUp,
                               // Only a field that announces itself as a username counts as
                               // evidence that this is a sign-in form; `usernameFor` will
                               // otherwise fall back to whatever text box came last.
                               usernameAnnounced: !!(user && looksLikeUsername(user)) });
            });
            return records;
        }
        // Where a formless login's submit button is expected to live.
        function scopeOf(record) {
            if (record.form) { return record.form; }
            var base = record.username ? commonAncestor(record.username, record.password) : record.password.parentElement;
            // Stop AT body, not one past it: the old guard only refused to step *to*
            // body, so a base that was already body climbed to <html> and the submit
            // search then ranged over the entire document.
            for (var i = 0; i < 3; i++) {
                if (!base || base === document.body || base === document.documentElement) { break; }
                var parent = base.parentElement;
                if (!parent || parent === document.body || parent === document.documentElement) { break; }
                base = parent;
            }
            return base || document.body;
        }
        // A username-only step (Google, Microsoft): a username-looking field on a page
        // with no visible password field at all.
        function isUsernameOnly(el) {
            if (!isUsernameCandidate(el) || !looksLikeUsername(el)) { return false; }
            return !Array.prototype.some.call(document.querySelectorAll('input[type=password]'), isPasswordField);
        }
        function classify(el) {
            if (!el || el.tagName !== 'INPUT') { return null; }
            var records = analyze();
            for (var i = 0; i < records.length; i++) {
                var record = records[i];
                if (record.passwords.indexOf(el) >= 0) { return { kind: 'password', record: record, usernameOnly: false }; }
                if (record.username === el) { return { kind: 'username', record: record, usernameOnly: false }; }
            }
            if (isUsernameOnly(el)) { return { kind: 'username', record: null, usernameOnly: true }; }
            return null;
        }

        // --- geometry -------------------------------------------------------------
        // CSS pixels relative to the top-level viewport, plus that viewport's width so
        // the native side can derive one scale factor covering page zoom. Null across
        // an origin boundary, where the offset cannot be computed and the panel falls
        // back to the toolbar button.
        function rectOf(el) {
            var rect = el.getBoundingClientRect();
            var x = rect.left, y = rect.top;
            var top = window;
            try {
                while (top !== top.parent) {
                    var frame = top.frameElement;
                    if (!frame) { return null; }
                    var frameRect = frame.getBoundingClientRect();
                    x += frameRect.left + frame.clientLeft;
                    y += frameRect.top + frame.clientTop;
                    top = top.parent;
                }
            } catch (e) { return null; }
            return { x: x, y: y, width: rect.width, height: rect.height, viewportWidth: top.innerWidth };
        }

        // --- focus ----------------------------------------------------------------
        var focused = null;
        var panel = { visible: false, hasSelection: false };
        // Filling focuses the username box and then the password box, which produces
        // real focus events. Without this the account panel springs back up over a form
        // Rocket has already completed.
        var suppressFocusUntil = 0;
        function reportFocus(el) {
            if (Date.now() < suppressFocusUntil) { return; }
            var info = classify(el);
            if (!info) {
                if (focused) { focused = null; panel.visible = false; post({ action: 'fieldBlurred' }); }
                return;
            }
            focused = { el: el, info: info };
            post({ action: 'fieldFocused', fieldID: idFor(el), kind: info.kind,
                   isSignUp: !!(info.record && info.record.isSignUp), usernameOnly: info.usernameOnly,
                   rect: rectOf(el) });
        }
        // Every listener below is trusted-only. A page can dispatch any DOM event it
        // likes and it reaches this world too, so an ungated `focusin` would let a page
        // raise the real account panel over a decoy of its own drawing, and an ungated
        // `submit` would let it forge a save prompt for a password it chose.
        //
        // `isTrusted` is not enough for focus: a page calling `el.focus()` from script
        // produces a trusted focusin. So a field only raises the panel when the user
        // just put focus there (a press on it or its label, or Tab) and it is plainly
        // on screen, never a 2 px box or one inside a transparent parent that a page
        // focused on its own and positioned where it liked.
        var lastGesture = { at: 0, target: null, viaTab: false };
        function userMovedFocusTo(el) {
            if (Date.now() - lastGesture.at > 1000) { return false; }
            if (lastGesture.viaTab) { return true; }
            var t = lastGesture.target;
            if (!t || t.nodeType !== 1) { return false; }
            if (t === el || el.contains(t)) { return true; }
            var label = t.closest('label');
            return !!label && label.control === el;
        }
        function plainlyVisible(el) {
            if (!isVisible(el)) { return false; }
            var rect = el.getBoundingClientRect();
            if (rect.width < 10 || rect.height < 8) { return false; }
            var opacity = 1;
            for (var node = el; node && node.nodeType === 1; node = node.parentElement) {
                opacity *= parseFloat(getComputedStyle(node).opacity) || 0;
            }
            if (opacity < 0.1) { return false; }
            // Whatever is drawn at the field's centre has to be the field: this is what
            // catches one covered by the page's own decoy.
            var hit = document.elementFromPoint(rect.left + rect.width / 2, rect.top + rect.height / 2);
            return !!hit && (hit === el || el.contains(hit));
        }
        document.addEventListener('pointerdown', function (e) {
            if (e.isTrusted) { lastGesture = { at: Date.now(), target: e.target, viaTab: false }; }
        }, true);
        document.addEventListener('keydown', function (e) {
            if (e.isTrusted) { lastGesture = { at: Date.now(), target: e.target, viaTab: e.key === 'Tab' }; }
        }, true);
        document.addEventListener('focusin', function (e) {
            if (!e.isTrusted) { return; }
            // Rocket's own el.focus() after a fill lands here with no gesture before it;
            // leaving `focused` alone is what keeps that from reading as a blur.
            if (classify(e.target) && !(userMovedFocusTo(e.target) && plainlyVisible(e.target))) { return; }
            reportFocus(e.target);
        }, true);
        document.addEventListener('focusout', function (e) {
            if (!e.isTrusted) { return; }
            if (focused && e.target === focused.el) {
                focused = null;
                panel.visible = false;
                post({ action: 'fieldBlurred' });
            }
        }, true);
        // Clicking a field that already has focus brings the list back, like Chrome.
        // Trusted only, so a page cannot use it to re-arm the panel on its own.
        // It is also the way in for a field the page focused itself on load, which no
        // longer raises the panel until the user clicks it.
        document.addEventListener('mousedown', function (e) {
            if (!e.isTrusted) { return; }
            if (e.target === document.activeElement && !panel.visible && classify(e.target)
                && plainlyVisible(e.target)) { reportFocus(e.target); }
        }, true);
        var moveTimer = null;
        function moved() {
            if (!focused || moveTimer) { return; }
            moveTimer = setTimeout(function () {
                moveTimer = null;
                if (focused) { post({ action: 'fieldMoved', fieldID: idFor(focused.el), rect: rectOf(focused.el) }); }
            }, 80);
        }
        window.addEventListener('scroll', moved, { capture: true, passive: true });
        window.addEventListener('resize', moved, { passive: true });

        // --- keys: only while the native panel is up, and only the keys it owns -----
        document.addEventListener('keydown', function (e) {
            // Synthetic events are the whole attack: DOM events reach listeners in
            // every world, so without this a page could dispatch ArrowDown + Enter at
            // a focused password field and drive the native panel into filling itself,
            // with no user interaction at all. `isTrusted` is read through this world's
            // own Event prototype, so a page cannot forge it.
            if (!e.isTrusted) { return; }
            if (!focused || e.target !== focused.el) { return; }
            var picking = panel.visible && panel.hasSelection;
            // Return with nothing selected is the user submitting the form.
            if (e.key === 'Enter' && !picking) { handleEnter(e); }
            if (!panel.visible) { return; }
            if (e.key === 'ArrowUp' || e.key === 'ArrowDown' || e.key === 'Escape' || (e.key === 'Enter' && picking)) {
                e.preventDefault();
                e.stopImmediatePropagation();
                post({ action: 'key', key: e.key });
            } else if (['Shift', 'Meta', 'Alt', 'Control', 'CapsLock'].indexOf(e.key) < 0) {
                panel.visible = false;
                post({ action: 'fieldBlurred' });
            }
        }, true);
        document.addEventListener('input', function (e) {
            // Rocket's own fills call touched.add directly, so gating this costs nothing.
            if (!e.isTrusted) { return; }
            if (e.target && e.target.tagName === 'INPUT') { touched.add(e.target); }
        }, true);

        // --- filling: the world's own native setter plus events, so React and Vue
        // notice the change instead of reverting it on the next render ---------------
        function setValue(el, value) {
            if (!el) { return; }
            suppressFocusUntil = Date.now() + 700;
            try { el.focus(); } catch (e) {}
            nativeValueSetter.call(el, value);
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
            touched.add(el);
        }
        // --- submitting after a fill ----------------------------------------------
        // Safari signs you in outright once Touch ID succeeds; this is the same idea.
        // Never called for a generated password on a sign-up form, where the person
        // still has other boxes to fill in.
        // Word-bounded, or "go" matches Google and Logout, "enter" matches Enterprise,
        // and "back" matches Feedback.
        var submitWords = /\b(log ?in|log ?on|sign ?in|sign ?on|submit|continue|next|proceed|done|go|ok)\b/i;
        // Loose on purpose: over-matching here only means Rocket declines to submit.
        // The destructive verbs are the point — a password box guarding "Delete account"
        // must never be treated as a sign-in form.
        var notSubmitWords = /forgot|reset|cancel|back|show|hide|reveal|toggle|sign ?up|register|create|new account|help|support|privacy|terms|remember|delete|remove|disable|deactivate|close|revoke|export|download|pay|purchase|buy|checkout|transfer|send|withdraw|authorat|authoris|authoriz|unlink|leave|destroy|erase|wipe|terminate|unsubscribe/i;

        /// Visible is not the same as clickable. Opacity does not inherit, so a button
        /// inside a faded-out modal computes opacity 1 on itself, and a control parked
        /// at left:-9999px has a perfectly ordinary rectangle.
        function isClickable(el) {
            if (!isVisible(el) || el.disabled || el.getAttribute('aria-disabled') === 'true') { return false; }
            var node = el;
            while (node && node !== document.documentElement) {
                var style = getComputedStyle(node);
                if (style.opacity === '0' || style.visibility === 'hidden'
                    || style.display === 'none' || style.pointerEvents === 'none') { return false; }
                node = node.parentElement;
            }
            var rect = el.getBoundingClientRect();
            if (rect.right < 1 || rect.bottom < 1) { return false; }
            // Where it is on screen, confirm it is what a click would actually land on.
            if (rect.top < window.innerHeight && rect.left < window.innerWidth) {
                var hit = document.elementFromPoint(rect.left + rect.width / 2, rect.top + rect.height / 2);
                if (!hit || (hit !== el && !el.contains(hit))) { return false; }
            }
            return true;
        }

        /// The control that signs you in. Every candidate must clear the allow-list —
        /// not merely miss the deny-list — because the deny-list can only ever name
        /// dangers someone thought of, and the cost of guessing wrong is pressing a
        /// button the user never asked for.
        function findSubmitButton(scope, record) {
            var candidates = scope.querySelectorAll(
                'button, input[type=submit], input[type=image], input[type=button], [role=button]');
            var strong = null, weak = null;
            for (var i = 0; i < candidates.length; i++) {
                var el = candidates[i];
                // It has to come after the password box. This is what stops the
                // "Continue with Google" row above a login form from being chosen.
                if (!precedes(record.password, el)) { continue; }
                if (record.form && el.form !== record.form && !record.form.contains(el)) { continue; }
                if (!isClickable(el)) { continue; }
                var label = ((el.textContent || '') + ' ' + (el.getAttribute('aria-label') || '')
                    + ' ' + (el.value || '') + ' ' + (el.getAttribute('title') || '')).trim();
                if (notSubmitWords.test(label) || !submitWords.test(label)) { continue; }
                var type = (el.getAttribute('type') || '').toLowerCase();
                if (type === 'submit' || type === 'image' || (el.tagName === 'BUTTON' && !type)) {
                    if (!strong) { strong = el; }
                } else if (!weak) { weak = el; }
            }
            return strong || weak;
        }

        // What a person does: Return in the password box. Frameworks listen for this,
        // and legacy handlers still read keyCode, which the constructor cannot set.
        function pressEnter(el) {
            if (!el) { return false; }
            try { el.focus(); } catch (e) {}
            ['keydown', 'keypress', 'keyup'].forEach(function (type) {
                var event = new KeyboardEvent(type, { key: 'Enter', code: 'Enter', bubbles: true, cancelable: true });
                try {
                    Object.defineProperty(event, 'keyCode', { get: function () { return 13; } });
                    Object.defineProperty(event, 'which', { get: function () { return 13; } });
                } catch (e) {}
                el.dispatchEvent(event);
            });
            return true;
        }

        function submitLogin(record, field) {
            var scope = scopeOf(record);
            var button = findSubmitButton(scope, record);
            // Clicking the real control is the most compatible route: it runs the
            // page's own click handlers and sends the button's name/value with the form.
            if (button) { button.click(); return true; }
            if (record.form) {
                if (typeof record.form.requestSubmit === 'function') {
                    try { record.form.requestSubmit(); return true; } catch (e) {}
                }
                try { record.form.submit(); return true; } catch (e) {}
            }
            return pressEnter(field || record.password);
        }

        function fill(fieldID, username, password, submit, generated) {
            var el = elements[fieldID];
            var info = classify(el);
            if (!info) { return false; }
            if (info.usernameOnly) {
                if (username != null) { setValue(el, username); }
                // The username-only step of a two-page sign-in: submitting is what
                // moves it on to the password screen.
                if (submit) {
                    setTimeout(function () {
                        var again = classify(el);
                        if (again && again.usernameOnly) { submitLogin({ form: el.form, password: el, username: el }, el); }
                    }, 150);
                }
                return true;
            }
            var record = info.record;
            if (username != null && record.username) { setValue(record.username, username); }
            if (password != null) {
                record.passwords.forEach(function (p) {
                    setValue(p, password);
                    filledByRocket.set(p, password);
                    if (generated) { generatedByRocket.set(p, password); }
                });
            }
            try { el.focus(); } catch (e) {}
            // Submitting needs positive evidence that this IS a sign-in form, not just
            // the absence of evidence that it is a sign-up. A lone password box guarding
            // "Enter your password to delete your account" has no username field, and
            // pressing its button is not something to guess at.
            if (submit && !record.isSignUp && record.usernameAnnounced) {
                var expected = password;
                // A beat first, so a framework has processed the input events and its
                // sign-in button is no longer disabled by its own validation.
                setTimeout(function () {
                    // The page owns those 150 ms: it can re-render the form, clear the
                    // box, or navigate. Submitting a stale or emptied form burns a login
                    // attempt, and enough of those lock an account.
                    var again = classify(el);
                    if (!again || again.usernameOnly || !again.record) { return; }
                    var current = again.record;
                    if (current.password !== record.password || current.isSignUp) { return; }
                    if (expected != null && current.password.value !== expected) { return; }
                    submitLogin(current, el);
                }, 150);
            }
            return true;
        }
        function fillActive(username, password, submit) {
            var el = focused ? focused.el : document.activeElement;
            if (classify(el)) { return fill(idFor(el), username, password, submit); }
            var records = analyze();
            if (!records.length) { return false; }
            return fill(idFor(records[0].password), username, password, submit);
        }
        function setPanelState(state) {
            panel.visible = !!state.visible;
            panel.hasSelection = !!state.hasSelection;
        }

        // --- saving: what was submitted, reported once per distinct value -----------
        var lastCapture = '';
        var watched = null;
        // A single-page login never navigates, so the form disappearing is the only
        // signal that the sign-in went through.
        var observer = new MutationObserver(function () {
            if (!watched) { return; }
            if (!watched.isConnected || !isVisible(watched)) {
                watched = null;
                observer.disconnect();
                post({ action: 'formVanished' });
            }
        });
        function capture(record) {
            var password = record.password.value;
            if (!password || !touched.has(record.password)) { return; }
            var username = record.username ? record.username.value : '';
            var key = username + ' ' + password;
            if (key === lastCapture) { return; }
            lastCapture = key;
            post({ action: 'credentialsSubmitted', url: location.href,
                   username: username, password: password, isSignUp: record.isSignUp,
                   filledByRocket: filledByRocket.get(record.password) === password,
                   generated: generatedByRocket.get(record.password) === password });
            watched = record.password;
            observer.observe(document.documentElement, { childList: true, subtree: true, attributes: true,
                                                         attributeFilter: ['style', 'class', 'hidden'] });
        }
        function captureUsername(el) {
            if (el && el.value) { post({ action: 'usernameSubmitted', username: el.value }); }
        }
        function captureAll(predicate) {
            analyze().forEach(function (record) { if (!predicate || predicate(record)) { capture(record); } });
        }
        function captureUsernameOnly() {
            var fields = Array.prototype.filter.call(document.querySelectorAll('input'), function (el) {
                return isUsernameOnly(el) && el.value;
            });
            if (fields.length) { captureUsername(fields[fields.length - 1]); }
        }
        function handleEnter(e) {
            var info = classify(e.target);
            if (!info) { return; }
            if (info.usernameOnly) { captureUsername(e.target); } else { capture(info.record); }
        }
        // A page's own form.requestSubmit() fires a trusted submit too, which let it
        // pick the moment, and the username, of a save prompt. A real submit follows a
        // key press or a click.
        document.addEventListener('submit', function (e) {
            if (!e.isTrusted || Date.now() - lastGesture.at > 2000) { return; }
            captureAll(function (record) { return record.form === e.target; });
            captureUsernameOnly();
        }, true);
        document.addEventListener('click', function (e) {
            if (!e.isTrusted) { return; }
            var button = e.target && e.target.closest
                ? e.target.closest('button, input[type=submit], input[type=button], input[type=image], [role=button]')
                : null;
            if (!button) { return; }
            captureAll(function (record) { return scopeOf(record).contains(button); });
            captureUsernameOnly();
        }, true);
        window.addEventListener('pagehide', function () { captureAll(null); });

        window.__rocketPasswords = { fill: fill, fillActive: fillActive, setPanelState: setPanelState };
    })();
    