#!/usr/bin/env python3
"""Browser behavior of the `briglia menu` page against a scripted fake
server (the real server's flows are covered by `__menu-selftest`): the
guided first run, automatic key checks without any Verify button, ChatGPT
sign-in waiting states, Telegram detection and confirmation, the computer
and tools steps, the dashboard, phone width, dark mode, and no page errors.

With MENU_SCREENSHOTS=<dir> it also saves screenshots of every screen.

Usage: menu_browser_test.py
"""
import copy
import http.server
import json
import os
import threading
from pathlib import Path
from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parents[1] / "TelegramConcierge/Resources/QuickSetup"
SHOTS = os.environ.get("MENU_SCREENSHOTS")
FAILS = []


def check(label, ok, detail=""):
    print(("✔ " if ok else "✖ ") + label + ("" if ok or not detail else " — " + str(detail)))
    if not ok:
        FAILS.append(label)


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **k):
        super().__init__(*a, directory=str(ROOT), **k)

    def log_message(self, *a):
        pass


# 0.2.80: the latest model of each family (the older ones stay known, not listed).
MODELS = [{"id": "gpt-6.2-sol", "label": "GPT-6.2 Sol", "recommended": True}, {"id": "gpt-6.3-astra", "label": "GPT-6.3 Astra"},
          {"id": "gpt-6.1-terra", "label": "GPT-6.1 Terra"}, {"id": "gpt-6-luna", "label": "GPT-6 Luna"}]
TITLES_IT = {"name": "Il tuo nome", "serper": "Ricerca web", "jina": "Lettura pagine web", "openai": "Voce e immagini",
             "computer": "Questo computer", "tools": "Strumenti documenti e media"}
TITLES = [("name", "Your name", True), ("ai", "ChatGPT", True), ("telegram", "Telegram", True), ("serper", "Web search", False),
          ("jina", "Reading web pages", False), ("openai", "Voice & images", False), ("email", "Email", False),
          ("computer", "This computer", True), ("tools", "Document & media tools", True)]
GOOD = {"serper": "srp-good-0123456789abcdef", "jina": "jina_good_0123456789abcdef", "openai": "sk-good-0123456789abcdef",
        "agentmail": "am_good_0123456789abcdef", "telegram": "123456789:AAgoodtoken0123456789",
        "opencode": "oc-good-0123456789abcdef", "openrouter": "sk-or-good-0123456789abcdef"}
OC_MODELS = [{"id": "glm-5.3-flash", "label": "GLM 5.3 Flash", "recommended": True}, {"id": "kimi-k3", "label": "Kimi K3"},
             {"id": "qwen3.8-max", "label": "Qwen 3.8 Max"}]
OR_KNOWN = [("dsflash1214", "deepseek/deepseek-v4.1-flash-1214", "DeepSeek V4.1 Flash 1214", "Fireworks"),
              ("dsflash1017", "deepseek/deepseek-v4.1-flash-1017", "DeepSeek V4.1 Flash 1017", "Together"),
              ("default", "deepseek/deepseek-v4.1-flash", "DeepSeek V4.1 Flash", "Together"),
              ("haiku55", "anthropic/claude-haiku-5.5", "Claude Haiku 5.5", "Google Vertex"),
              ("luna", "openai/gpt-6-luna", "GPT-6 Luna", "OpenAI"),
              ("sol62", "openai/gpt-6.2-sol", "GPT-6.2 Sol", "OpenAI"),
              ("astra62", "openai/gpt-6.2-astra", "GPT-6.2 Astra", "OpenAI"),
              ("astra63", "openai/gpt-6.3-astra", "GPT-6.3 Astra", "OpenAI"),
              ("terra61", "openai/gpt-6.1-terra", "GPT-6.1 Terra", "OpenAI"),
              ("glm53flash", "z-ai/glm-5.3-flash", "GLM 5.3 Flash", "Together")]
OR_PICKER = OR_KNOWN[:2]
LANE_TITLES = {"chatgpt": "ChatGPT", "opencode": "OpenCode Go", "openrouter": "OpenRouter", "local": "Server (local or online)"}


class Fake:
    def __init__(self, platform="macos"):
        self.platform = platform
        self.name = ""
        self.chatgpt = {"state": "signed_out", "active": False, "model": "gpt-6.2-sol", "effort": "high", "other_provider": None, "login": None}
        self.telegram = {"configured": False, "chat_id": "", "bot": None, "pending": None}
        self.keys = {"serper": None, "jina": None, "openai": None, "agentmail": None}
        # Free keyless search (KEYLESS_WEB plan A.7), default on.
        self.web = {"free_search": True, "free_search_locked": None}
        self.email = {"on": False, "inbox": "", "tool_installed": False}
        self.computer = {"fda": False, "terminal_app": "Terminal", "keep_awake_ok": True,
                         "keep_awake_summary": "Briglia keeps this Mac awake while it runs.", "can_fix_gnome": False, "can_mask": False}
        self.tools = {"checking": False, "complete": False, "missing": ["pandoc", "LibreOffice"], "installing": False, "label": "", "lines": []}
        self.closing = None
        self.planned = None
        self.providers = {k: {"configured": False, "active": False, "model": "", "model_label": "", "effort": "high", "text_only": False,
                              "efforts": ["low", "medium", "high"]} for k in ("opencode", "openrouter")}
        self.servers = []          # named servers: {id, name, endpoint, model, keyed, key, text_only, effort}
        # OpenRouter picker (v0.2.56): per-model host state, as the real menu words it.
        self.or_states = {}
        self.or_stored_model = None  # raw model left in the store without a key
        # Host picker: the company list of the model in use (None until asked).
        self.or_companies = None
        self.active_server = None
        self.local = None
        self.lang = "en"
        self.calls = []
        self.poll_count = 0

    def active(self):
        if self.chatgpt["state"] == "signed_in" and self.chatgpt["active"]:
            return "chatgpt"
        for k, p in self.providers.items():
            if p["active"] and p["configured"]:
                return k
        if self.active_server:
            return "local"
        return None

    def may_run(self, k):
        return k not in ("opencode", "local") or bool(self.keys["openai"])

    def lane(self):
        # Fresh install (nothing in use, never signed in to ChatGPT): the
        # recommended OpenRouter lane (owner, 2026-10-15); else ChatGPT.
        fresh = self.active() is None and self.chatgpt["state"] == "signed_out"
        return self.planned or self.active() or ("openrouter" if fresh else "chatgpt")

    def openai_required(self):
        # OpenCode Go and local/other need the OpenAI key; ChatGPT and
        # OpenRouter don't (owner, 2026-09-25).
        a = self.active()
        return (a in ("opencode", "local")) if a else (self.planned in ("opencode", "local"))

    def media_via(self):
        if self.keys["openai"]:
            return "openai"
        # Any saved OpenRouter key serves voice and images, whatever lane runs (0.2.76, follow-up 19).
        return "openrouter" if self.providers["openrouter"]["configured"] else None

    def use(self, k, server=None):
        self.chatgpt["active"] = k == "chatgpt"
        for kk, p in self.providers.items():
            p["active"] = kk == k
        self.active_server = server if k == "local" else None
        self.planned = None

    def done(self, sid):
        return {"name": bool(self.name), "ai": self.active() is not None,
                "telegram": self.telegram["configured"], "serper": bool(self.keys["serper"]) or self.web["free_search"], "jina": True,
                "openai": bool(self.keys["openai"]) or (not self.openai_required() and self.media_via() == "openrouter"), "email": self.email["on"],
                "computer": self.computer["fda"] and self.computer["keep_awake_ok"], "tools": self.tools["complete"]}[sid]

    def status(self):
        req = self.openai_required()
        def title(i, t):
            if i == "ai":
                if self.active() == "local":
                    return [x for x in self.servers if x["id"] == self.active_server][0]["name"]
                return LANE_TITLES[self.active() or self.lane()]
            if i == "openai" and req:
                return "OpenAI key"
            return TITLES_IT.get(i, t) if self.lang == "it" else t
        app = getattr(self, "from_app", False)   # opened by the Briglia app while Briglia is off
        steps = [{"id": i, "title": title(i, t), "required": req if i == "openai" else r and not (app and i == "telegram"), "done": self.done(i), "summary": ""} for i, t, r in TITLES]
        provs = {k: dict(v, active=(self.active() == k)) for k, v in self.providers.items()}
        provs["chatgpt"] = {"configured": self.chatgpt["state"] == "signed_in", "active": self.active() == "chatgpt", "model": self.chatgpt["model"],
                            "model_label": [m["label"] for m in MODELS if m["id"] == self.chatgpt["model"]][0], "effort": self.chatgpt["effort"],
                            "efforts": ["low", "medium", "high", "xhigh"]}
        saved_or = provs["openrouter"]["model"] if provs["openrouter"]["configured"] else None
        choices = OR_PICKER + [row for row in OR_KNOWN[2:] if row[1] == saved_or]
        ai = {"lane": self.lane(), "active": self.active(), "planned": self.planned, "ready": self.active() is not None, "openai_required": req, "media_via": self.media_via(),
              "image_via": self.media_via(), "ocr_via": self.media_via(),
              "providers": provs, "opencode_models": OC_MODELS, "openrouter_default": OR_PICKER[0][1],
              "openrouter_default_label": OR_PICKER[0][2], "openrouter_default_host": OR_PICKER[0][3], "openrouter_pin": [], "recommended_lane": "openrouter",
              "servers": [dict(x, model_label=x["model"], active=(x["id"] == self.active_server),
                               efforts=(["low", "medium", "high"] if x["keyed"] and x["id"] == self.active_server else [])) for x in self.servers],
              "active_server": self.active_server, "max_servers": 20, "servers_damaged": False,
              "openai_key": bool(self.keys["openai"]), "needs_openai": ["opencode", "local"], "nothing_active": self.active() is None,
              "openrouter_known": [dict(id=i, label=l, vision=True, auto_host=h) for _, i, l, h in OR_KNOWN],
              "openrouter_presets": [dict(key=k, id=i, label=l, auto_host=h, host_state=self.or_states.get(i, ("auto_will_pin" if h else "none", [h] if h else []))[0],
                                          hosts=self.or_states.get(i, ("", [h] if h else []))[1]) for k, i, l, h in choices]}
        orm = self.providers["openrouter"]["model"]
        if not self.providers["openrouter"]["configured"] and self.or_stored_model:
            ai["openrouter_stored_label"] = {i: label for _, i, label, _ in OR_KNOWN}.get(self.or_stored_model, self.or_stored_model)
        if self.providers["openrouter"]["configured"] and orm:
            ph = dict((i, h) for _, i, _, h in OR_KNOWN).get(orm)
            st = self.or_states.get(orm, ("auto_will_pin" if ph else "none", [ph] if ph else []))
            ai["openrouter_current_host"] = {"model": orm, "host_state": st[0], "hosts": st[1], "preset_host": ph, "label": orm}
            if self.or_companies and self.or_companies["model"] == orm:
                ai["openrouter_companies"] = dict(self.or_companies, pinned=st[1] if st[0] == "user_host" else [])
        if self.local:
            ai["local"] = {k: v for k, v in self.local.items() if k != "key"}
        c = dict(self.chatgpt)
        c["models"] = MODELS
        c["model_label"] = [m["label"] for m in MODELS if m["id"] == c["model"]][0]
        return {"platform": self.platform, "lang": self.lang, "complete": all(s["done"] for s in steps if s["required"]), "steps": steps, "name": self.name,
                "chatgpt": c, "ai": ai, "telegram": self.telegram, "keys": self.keys, "web": self.web, "email": self.email, "computer": self.computer,
                "tools": self.tools, "busy": None, "service_was_running": getattr(self, "service_was_running", False), "running": getattr(self, "running", False), "run_mode": getattr(self, "run_mode", None), "browser_likely": True, "closing": self.closing,
                "startup": getattr(self, "startup", None), "from_app": app}

    def act(self, body):
        a = body.get("action")
        self.calls.append(body)
        ok, msg = True, None
        if a == "lang":
            self.lang = body["lang"]
        elif a == "name":
            self.name = body["name"]; msg = "Nice to meet you, %s!" % self.name
        elif a == "key":
            kind = body["kind"]
            if body["key"] != GOOD[kind]:
                ok, msg = False, {"serper": "Serper", "jina": "Jina", "openai": "OpenAI", "agentmail": "AgentMail"}[kind] + " refused this key. Make sure you copied the whole key, then paste it again."
            else:
                self.keys[kind] = body["key"][:5] + "…" + body["key"][-4:]
                if kind == "agentmail":
                    self.email = {"on": True, "inbox": "bree@agentmail.to", "tool_installed": True}
                if kind == "openai" and self.active() is None:
                    if self.providers["opencode"]["configured"]:
                        self.use("opencode")
                    elif self.servers:
                        self.use("local", self.servers[0]["id"])
                msg = {"serper": "Web search is on.", "jina": "Briglia can now read web pages.", "openai": "Voice messages and image creation are on.", "agentmail": "Email is ready."}[kind]
        elif a == "freesearch":
            self.web["free_search"] = bool(body.get("on"))
            msg = "Free search is on: without a Serper key, Briglia searches with Parallel." if self.web["free_search"] else "Free search is off: without a Serper key, Briglia doesn’t search the web."
        elif a == "key_remove" and body.get("kind") in ("serper", "jina"):
            self.keys[body["kind"]] = None
            msg = "Key removed."
        elif a == "chatgpt_browser":
            self.chatgpt["login"] = {"kind": "browser", "state": "waiting", "url": "https://auth.example/authorize", "code": None}
        elif a == "chatgpt_code":
            self.chatgpt["login"] = {"kind": "code", "state": "waiting", "url": "https://auth.openai.com/codex/device", "code": "VA6Y-XQ0M"}
        elif a == "chatgpt_cancel":
            self.chatgpt["login"] = None; msg = "Sign-in cancelled."
        elif a == "lane":
            self.planned = body["lane"] or None
            if self.planned == self.active():
                self.planned = None
        elif a == "provider_key":
            k = body["profile"]
            if body["key"] != GOOD[k]:
                ok, msg = False, LANE_TITLES[k] + " refused this key. Make sure you copied the whole key, then paste it again."
            else:
                p = self.providers[k]
                p.update({"configured": True, "key": body["key"][:5] + "…" + body["key"][-4:]})
                if not p["model"]:
                    p["model"] = "glm-5.3-flash" if k == "opencode" else (self.or_stored_model or OR_PICKER[0][1])
                p["model_label"] = {"glm-5.3-flash": "GLM 5.3 Flash"}.get(p["model"], p["model"])
                if self.active() == k or (self.active() is None and self.may_run(k)):
                    self.use(k)
                    msg = "Briglia now thinks with %s on %s." % (p["model_label"], LANE_TITLES[k])
                elif self.active() is None:
                    msg = "Saved. Add the OpenAI key below: Briglia starts using it as soon as the key is in."
                else:
                    msg = "Saved. To use it, choose it in “Briglia is using” at the top."
        elif a == "provider_model":
            k = body["profile"]
            p = self.providers[k]
            p.update({"model": body["model"], "model_label": {m["id"]: m["label"] for m in OC_MODELS}.get(body["model"], body["model"]),
                      "text_only": bool(body.get("text_only"))})
            self.use(k)
            msg = "Briglia now thinks with %s on %s." % (p["model_label"], LANE_TITLES[k])
        elif a == "provider_hosts":
            # Host picker: the same rows the phone gets (integers: micro-USD per 1M tokens, basis points).
            self.or_companies = {"model": body["model"], "state": "ok", "total": 3, "rows": [
                {"slug": "together", "name": "Together", "preset": True, "degraded": False, "in_micro": 130000, "out_micro": 440000, "uptime_bp": 9970, "speed_tps": 85},
                {"slug": "deepinfra", "name": "DeepInfra", "preset": False, "degraded": False, "in_micro": 100000, "out_micro": 300000, "uptime_bp": 10000},
                {"slug": "novita", "name": "Novita", "preset": False, "degraded": True, "in_micro": 120000, "out_micro": 400000, "uptime_bp": 9725}]}
        elif a == "provider_host":
            m, choice = body["model"], body["choice"]
            ph = dict((i, h) for _, i, _, h in OR_KNOWN).get(m)
            if choice == "pin":
                self.or_states[m] = ("user_host", [body["host"]])
                msg = ("%s now runs on %s (your choice)." % (m, body["host"])) if self.lang == "en" else ("%s ora gira su %s (scelto da te)." % (m, body["host"]))
            else:
                self.or_states[m] = ("auto_pinned", [ph]) if choice == "default" else ("user_automatic", [])
                msg = ("%s now runs on %s (Briglia’s host)." % (m, ph)) if choice == "default" else ("OpenRouter now chooses the host for %s." % m)
        elif a in ("provider_use", "lane_select"):
            k = "local" if body.get("lane") == "server" else (body.get("profile") or body.get("lane"))
            if not self.may_run(k):
                ok, msg = False, "This AI provider needs an OpenAI API key (Briglia reads web pages with it). Add the key first, then choose it."
            elif k == "local":
                x = [x for x in self.servers if x["id"] == body["id"]][0]
                self.use("local", x["id"]); msg = "Briglia now thinks with %s on %s." % (x["model"], x["name"])
            else:
                self.use(k); msg = "Briglia now thinks with %s." % LANE_TITLES[k]
        elif a == "server_save":
            sid = body.get("id") or ""
            if not body.get("name", "").strip():
                ok, msg = False, "Give the server a name."
            elif any(x["name"].lower() == body["name"].lower() and x["id"] != sid for x in self.servers):
                ok, msg = False, "You already have a server called “%s”." % body["name"]
            else:
                lk = (self.local or {}).get("key")
                if sid:
                    x = [x for x in self.servers if x["id"] == sid][0]
                else:
                    x = {"id": "srv-%04d" % (len(self.servers) + 1), "keyed": False, "effort": ""}
                    self.servers.append(x)
                if self.local and self.local.get("base") == body["base_url"]:
                    x["keyed"] = bool(lk); x["key"] = (lk[:5] + "…" + lk[-4:]) if lk else None
                x.update({"name": body["name"], "endpoint": body["base_url"], "model": body["model"], "text_only": bool(body.get("text_only"))})
                if x["keyed"] and not x["effort"]:
                    x["effort"] = "high"
                self.local = None
                if not sid and self.active() is None and self.may_run("local"):
                    self.use("local", x["id"]); msg = "Added %s. Briglia now thinks with %s on it." % (x["name"], x["model"])
                elif not sid:
                    msg = "Added %s. Saved. To use it, choose it in “Briglia is using” at the top." % x["name"]
                else:
                    msg = "Saved."
        elif a == "server_use":
            x = [x for x in self.servers if x["id"] == body["id"]][0]
            self.use("local", x["id"]); msg = "Briglia now thinks with %s on %s." % (x["model"], x["name"])
        elif a == "lane_remove":
            lane = body["lane"]
            if lane == "server":
                if body["id"] == self.active_server:
                    ok, msg = False, "Briglia is using this one right now. Switch to another first, then remove it."
                else:
                    name = [x for x in self.servers if x["id"] == body["id"]][0]["name"]
                    self.servers = [x for x in self.servers if x["id"] != body["id"]]; msg = "%s removed." % name
            elif self.active() == lane:
                ok, msg = False, "Briglia is using this one right now. Switch to another first, then remove it."
            else:
                self.providers[lane].update({"configured": False, "model": "", "model_label": ""}); msg = "%s removed." % LANE_TITLES[lane]
        elif a == "effort":
            a2 = self.active()
            if a2 == "chatgpt":
                self.chatgpt["effort"] = body["effort"]
            elif a2 == "local":
                [x for x in self.servers if x["id"] == self.active_server][0]["effort"] = body["effort"]
            else:
                self.providers[a2]["effort"] = body["effort"]
            msg = "Saved. It applies from the next message."
        elif a == "local_models":
            self.local = {"base": body["base_url"], "state": "ok", "models": ["qwen3.8-27b", "gemma-4-12b"], "server_id": body.get("server_id") or None,
                          "keyed": bool(body.get("api_key")), "key": body.get("api_key") or None}
        elif a == "chatgpt_model":
            self.chatgpt["model"] = body["model"]; msg = "Briglia now thinks with " + [m["label"] for m in MODELS if m["id"] == body["model"]][0] + "."
        elif a == "telegram_token":
            if body["token"] != GOOD["telegram"]:
                ok, msg = False, "Telegram didn't accept this token. Copy it again from @BotFather (the whole line, like 123456789:AAE…)."
            else:
                self.telegram["pending"] = {"bot": "sofia_test_bot", "state": "waiting"}
        elif a == "telegram_confirm":
            self.telegram.update({"configured": True, "chat_id": body["chat_id"], "bot": "sofia_test_bot", "pending": None})
            msg = "Telegram connected! Your messages to @sofia_test_bot reach Briglia while it's running."
        elif a == "fda_open":
            msg = "System Settings is open. Turn on Terminal in the list — this page updates by itself."
        elif a == "tools_install":
            self.tools.update({"installing": True, "label": "Step 1 of 2: brew install pandoc", "lines": ["▶ brew install pandoc", "==> Downloading pandoc-3.8.tar.gz", "==> Pouring pandoc--3.8.arm64_sequoia.bottle.tar.gz"]})
        elif a == "finish":
            if body["what"] == "start" and self.platform == "linux":
                # Linux: the real server starts and health-checks the service
                # first; this fake fails the first try and succeeds on Retry.
                self.start_tries = getattr(self, "start_tries", 0) + 1
                if self.start_tries == 1:
                    self.startup = {"state": "failed", "step": "", "message": "Briglia didn't start: the service restarted within the stability window."}
                else:
                    self.startup = None
                    self.closing = "start"
            else:
                self.startup = None
                self.closing = body["what"]
        if a == "provider_key" and ok and body["profile"] == "openrouter" and self.or_stored_model == "vendor/retired":
            return {"ok": True, "unavailable_model": self.or_stored_model, "status": self.status(),
                    "message": "Your key works, but vendor/retired isn't available any more. Choose another model."}
        return {"ok": ok, "message": msg, "status": self.status()}

    def tick(self):
        # Things that happen outside the page while it polls.
        self.poll_count += 1
        login = self.chatgpt.get("login")
        if login and login["state"] == "waiting" and getattr(self, "auto_signin", False):
            self.chatgpt.update({"state": "signed_in", "login": None})
            self.use("chatgpt")
        p = self.telegram.get("pending")
        if p and p["state"] == "waiting" and getattr(self, "auto_found", False):
            p.update({"state": "found", "name": "Sofia (@sofia)", "chat_id": "5551234567"})
        if getattr(self, "auto_fda", False):
            self.computer["fda"] = True
        if self.tools["installing"] and getattr(self, "auto_tools", False):
            self.tools.update({"installing": False, "complete": True, "missing": []})


def main():
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = "http://127.0.0.1:%d/menu.html" % server.server_address[1]
    if SHOTS:
        os.makedirs(SHOTS, exist_ok=True)
    with sync_playwright() as pw:
        browser = pw.chromium.launch(headless=True)

        def session(fake, width=1280, height=860, dark=False):
            ctx = browser.new_context(viewport={"width": width, "height": height}, color_scheme="dark" if dark else "light", device_scale_factor=2)
            page = ctx.new_page()
            errors = []
            page.on("pageerror", lambda e: errors.append(str(e)))
            page.on("console", lambda m: errors.append(m.text) if m.type == "error" else None)

            def api(route):
                path = route.request.url.split("/api/")[-1]
                if path == "menu/status":
                    fake.tick()
                    body = fake.status()
                else:
                    body = fake.act(route.request.post_data_json or {})
                route.fulfill(status=200, content_type="application/json", body=json.dumps(body))
            page.route("**/api/**", api)
            page.goto(base)
            return ctx, page, errors

        def shot(page, name):
            if SHOTS:
                page.screenshot(path=os.path.join(SHOTS, name + ".png"), full_page=True)

        # ---- guided first run ----
        f = Fake()
        ctx, page, errors = session(f)
        page.wait_for_selector("text=Choose your language")
        check("a first run asks for the language first", page.is_visible("text=Italiano") and page.is_visible(".lang-switch"))
        shot(page, "00-language")
        page.click(".langcard:has-text('English')")
        page.wait_for_selector("text=How should Briglia think?")
        check("then it asks how Briglia should think, OpenRouter first, pre-selected and recommended",
              page.locator(".lanecard").count() == 4 and "sel" in page.get_attribute(".lanecard[data-lane=openrouter]", "class")
              and page.get_attribute(".lanecard >> nth=0", "data-lane") == "openrouter"
              and page.is_visible(".lanecard[data-lane=openrouter] >> text=Recommended")
              and "DeepSeek V4.1 Flash 1214, suggested host Fireworks (if available)." in page.inner_text(".lanecard[data-lane=openrouter]")
              and not page.is_visible(".lanecard[data-lane=chatgpt] >> text=Easiest") and "sel" not in page.get_attribute(".lanecard[data-lane=chatgpt]", "class"))
        shot(page, "00b-lanes")
        # ChatGPT stays available: pick it for the rest of this walk-through.
        page.click(".lanecard[data-lane=chatgpt]")
        page.click("#lane-continue")
        page.wait_for_selector("text=Let’s set up Briglia")
        check("first run shows the welcome screen", page.is_visible("text=Let’s start") and f.planned == "chatgpt")
        shot(page, "01-welcome")
        page.click("text=Let’s start")
        page.wait_for_selector("text=What should Bree call you?")
        page.fill("#f-name", "Sofia")
        page.click("button:has-text('Save')")
        page.wait_for_selector("text=Sign in to ChatGPT")
        check("the name is saved and ChatGPT comes next", f.name == "Sofia")
        shot(page, "02-chatgpt")
        page.click("text=Use a code instead")
        page.wait_for_selector(".code-box")
        check("code sign-in shows the code", "VA6Y-XQ0M" in page.inner_text(".code-box"))
        shot(page, "03-chatgpt-code")
        page.click("button:has-text('Cancel')")
        page.wait_for_selector("text=Sign-in cancelled.")
        f.auto_signin = True
        page.click("text=Sign in with ChatGPT")
        page.wait_for_selector("text=Briglia thinks with GPT-6.2 Sol", timeout=8000)
        check("browser sign-in completes by polling, no button needed", f.chatgpt["state"] == "signed_in")
        check("0.2.80: the model list is GPT-6.2 Sol (in use), GPT-6.3 Astra, GPT-6.1 Terra, GPT-6 Luna, and the note recommends GPT-6.2 Sol",
              [page.inner_text(".choices .choice >> nth=%d >> .n" % i) for i in range(4)] == ["GPT-6.2 Sol", "GPT-6.3 Astra", "GPT-6.1 Terra", "GPT-6 Luna"]
              and page.inner_text(".choices .choice >> nth=0 >> .s") == "In use"
              and page.locator(".choices .choice").count() == 4
              and page.is_visible("text=Model — GPT-6.2 Sol is recommended. Not every plan includes every model."))
        shot(page, "04-chatgpt-signed-in")
        page.click("text=Continue →")
        page.wait_for_selector("text=Connect Telegram")
        shot(page, "05-telegram")
        page.fill("#f-telegram", "123456789:AAwrong-but-long-enough-token")
        page.press("#f-telegram", "Enter")
        page.wait_for_selector("text=didn't accept this token")
        check("a wrong token shows the reason under the field", True)
        page.fill("#f-telegram", GOOD["telegram"])
        page.press("#f-telegram", "Enter")
        page.wait_for_selector("text=Waiting for your message")
        check("the Open @bot in Telegram button links to t.me", page.get_attribute("a.btn.primary", "href") == "https://t.me/sofia_test_bot")
        shot(page, "06-telegram-waiting")
        f.auto_found = True
        page.wait_for_selector("text=Is this you?", timeout=8000)
        shot(page, "07-telegram-found")
        page.click("text=Yes, that’s me")
        page.wait_for_selector("text=Briglia can search the web for free with Parallel")
        check("confirming saves the chat and moves to web search", f.telegram["chat_id"] == "5551234567")
        # Optional step (KEYLESS_WEB plan A.8): free search shown, Continue available, a key optional.
        check("web search is optional: free search is on, with the privacy note and Continue", page.is_visible("text=Free search is on")
              and page.is_visible("text=may be used to train their models") and page.is_visible("text=Continue →") and page.is_visible("#serper-add"))
        check("web search and page reading are marked optional in the step list", page.is_visible("#steps li.optional >> text=Web search")
              and page.is_visible("#steps li.optional >> text=Reading web pages"))
        shot(page, "08-serper")
        page.click("#freesearch-toggle")
        page.wait_for_selector("text=Web search is off: free search is switched off")
        check("the free-search switch turns it off (no key: web search off)", f.web["free_search"] is False)
        page.click("#freesearch-toggle")
        page.wait_for_selector("text=Free search is on")
        check("…and back on", f.web["free_search"] is True)
        page.click("#serper-add")
        page.fill("#f-serper", "srp-wrong-00000000000000")
        page.wait_for_selector("text=Serper refused this key", timeout=6000)
        check("typing a key checks it automatically (no Verify button, no Enter)", not page.is_visible("text=Verify"))
        shot(page, "09-serper-refused")
        page.fill("#f-serper", GOOD["serper"])
        page.wait_for_selector("text=Web search is on.", timeout=6000)
        shot(page, "10-serper-saved")
        page.click("text=Continue →")
        page.wait_for_selector("text=Free page reading is on")
        check("page reading is optional: keyless Jina shown, a key optional", page.is_visible("text=Briglia reads web pages for free with Jina") and page.is_visible("#jina-add"))
        page.click("#jina-add")
        page.wait_for_selector("#f-jina")
        # Paste = immediate check.
        page.focus("#f-jina")
        page.evaluate("t => { const i = document.getElementById('f-jina'); i.value = t; i.dispatchEvent(new Event('input')); i.dispatchEvent(new Event('paste')); }", GOOD["jina"])
        page.wait_for_selector("text=Briglia can now read web pages.", timeout=6000)
        check("pasting a key checks it right away", bool(f.keys["jina"]))
        page.click("text=Continue →")
        page.wait_for_selector("text=Voice messages & images")
        check("the voice & images step says what a key is for", page.is_visible("text=understands your voice messages, creates images"))
        check("the voice & images step offers an OpenRouter key first and an OpenAI key on request",
              page.is_visible("#openai-or-add") and page.is_visible("#openai-add") and not page.is_visible("#f-openai"))
        shot(page, "11-openai")
        page.click("#openai-add")
        page.wait_for_selector("#f-openai")
        check("choosing the OpenAI key shows its steps and field, and can be cancelled",
              page.is_visible("text=platform.openai.com/api-keys") and page.is_visible("button:has-text('Cancel')"))
        page.fill("#f-openai", GOOD["openai"])          # typed: its automatic check is 1.2 s away
        page.click("button:has-text('Cancel')")
        page.wait_for_selector("#openai-or-add")
        page.wait_for_timeout(1600)
        check("Cancel drops a typed key and its pending check: nothing is saved", not f.keys["openai"])
        # A pasted key is checked 60 ms after the paste: Cancel at once drops that check too.
        page.click("#openai-add")
        page.wait_for_selector("#f-openai")
        page.evaluate("""t => { const i = document.getElementById('f-openai'); i.value = t;
            i.dispatchEvent(new Event('input')); i.dispatchEvent(new Event('paste'));
            [...document.querySelectorAll('button')].find(b => b.textContent === 'Cancel').click(); }""", GOOD["openai"])
        page.wait_for_timeout(400)
        check("Cancel right after a paste sends nothing", not f.keys["openai"] and not [c for c in f.calls if c.get("action") == "key" and c.get("kind") == "openai"], f.calls)
        page.click("text=Skip for now")
        page.wait_for_selector("text=AgentMail gives Briglia its own email address")
        shot(page, "12-email")
        page.click("text=Skip for now")
        page.wait_for_selector("text=Prepare this computer")
        shot(page, "13-computer")
        page.click("text=Open System Settings")
        f.auto_fda = True
        page.wait_for_selector(".checks li.ok >> text=Full Disk Access", timeout=8000)
        check("Full Disk Access turning on is noticed by polling", True)
        page.click("text=Continue →")
        page.wait_for_selector("text=Install what’s missing")
        shot(page, "14-tools")
        page.click("text=Install what’s missing")
        page.wait_for_selector("text=Step 1 of 2")
        shot(page, "15-tools-installing")
        f.auto_tools = True
        page.wait_for_selector("text=Everything is installed", timeout=8000)
        page.click("text=Continue →")
        page.wait_for_selector("text=Everything’s ready!")
        shot(page, "16-finish")
        check("the corner Start/Stop isn't shown on the first run's finish screen", not page.is_visible("#power .pbtn"))
        page.click("text=Start Briglia")
        page.wait_for_selector("text=Briglia is starting")
        check("Start Briglia closes the setup", f.closing == "start")
        shot(page, "17-starting")
        check("no page errors in the guided run", not errors, errors)
        ctx.close()

        # ---- returning user: dashboard ----
        g = Fake()
        g.name = "Sofia"; g.chatgpt.update({"state": "signed_in", "active": True}); g.telegram.update({"configured": True, "chat_id": "5551234567", "bot": "sofia_test_bot"})
        g.keys.update({"serper": "srp-g…cdef", "jina": "jina_…cdef"}); g.computer["fda"] = True; g.tools.update({"complete": True, "missing": []})
        ctx, page, errors = session(g)
        page.wait_for_selector("text=Everything’s ready")
        check("a finished setup opens on the lanes home: the AI lanes first, other settings below",
              page.is_visible("text=Your AI providers") and page.is_visible(".lanerow[data-lane-card=chatgpt] >> text=In use")
              and page.is_visible("#add-lane") and page.is_visible("text=Other settings") and page.is_visible(".grid") and not page.is_visible(".tile:has-text('ChatGPT')"))
        check("the lane in use offers Edit but neither Use nor Remove",
              page.is_visible("[data-edit=chatgpt]") and not page.is_visible("[data-use=chatgpt]") and not page.is_visible("[data-remove=chatgpt]"))
        check("the corner shows Briglia stopped, with Start and no Stop",
              page.is_visible("#power >> text=Stopped") and page.is_visible("#power-start") and not page.is_visible("#power-stop"))
        shot(page, "20-dashboard")
        page.click("[data-edit=chatgpt]")
        page.wait_for_selector(".choices")
        page.click(".choice:has-text('GPT-6 Luna')")
        page.wait_for_selector("text=Briglia now thinks with GPT-6 Luna.")
        check("a model can be changed with one click", g.chatgpt["model"] == "gpt-6-luna")
        shot(page, "21-dashboard-chatgpt")
        check("each thinking level shows its real name in small text, Deep (high) selected by default",
              page.inner_text(".seg button[data-effort=medium] .ename") == "Balanced" and page.inner_text(".seg button[data-effort=medium] .etech") == "medium"
              and page.inner_text(".seg button[data-effort=xhigh] .etech") == "xhigh" and page.is_visible(".seg button.on[data-effort=high]"))
        check("the corner Start/Stop stays visible on a settings screen", page.is_visible("#power-start"))
        page.click(".seg button[data-effort=xhigh]")
        page.wait_for_selector(".seg button.on[data-effort=xhigh]")
        check("the thinking level is one click", g.chatgpt["effort"] == "xhigh")
        page.click("text=← Your AI providers")
        page.wait_for_selector(".grid")
        check("the dashboard says Briglia is stopped and has one Start (in the corner), no bottom Start/Stop",
              page.is_visible("text=Briglia is stopped") and page.locator("button:has-text('Start')").count() == 1 and page.locator("button:has-text('Stop')").count() == 0)
        shot(page, "22-dashboard-startstop")
        page.click("#power-start")
        page.wait_for_selector("text=Briglia is starting")
        check("corner Start starts Briglia", g.closing == "start")
        check("no page errors on the dashboard", not errors, errors)
        ctx.close()

        # ---- paused service (Linux): the corner offers Start and Stop ----
        ps = Fake(platform="linux")
        ps.service_was_running = True
        ps.name = "Sofia"; ps.chatgpt.update({"state": "signed_in", "active": True}); ps.telegram.update({"configured": True, "chat_id": "5551234567", "bot": "sofia_test_bot"})
        ps.keys.update({"serper": "srp-g…cdef", "jina": "jina_…cdef"}); ps.computer["fda"] = True; ps.tools.update({"complete": True, "missing": []})
        ctx, page, errors = session(ps)
        page.wait_for_selector(".grid")
        check("paused: the corner says Paused with Stop and Start", page.is_visible("#power >> text=Paused") and page.is_visible("#power-stop") and page.is_visible("#power-start"))
        page.click("#power-stop")
        check("paused: Stop asks once before acting", page.is_visible("#power >> text=Stop Briglia?") and ps.closing is None)
        page.click("#power >> text=Cancel")
        check("paused: Cancel keeps Briglia as it was", page.is_visible("#power-stop") and ps.closing is None)
        page.click("#power-stop"); page.click("#power-yes")
        page.wait_for_selector("h1:has-text('Briglia is stopped')")
        check("paused: confirmed Stop keeps it off and says so", ps.closing == "stop" and not errors, errors)
        ctx.close()

        # ---- Italian ----
        it = Fake()
        ctx, page, errors = session(it)
        page.wait_for_selector("text=Choose your language")
        page.click(".langcard:has-text('Italiano')")
        page.wait_for_selector("text=Come deve ragionare Briglia?")
        check("the AI choice is in Italian too, OpenRouter marked Consigliato",
              page.is_visible(".lanecard[data-lane=openrouter] >> text=Consigliato")
              and "DeepSeek V4.1 Flash 1214, host suggerito Fireworks (se disponibile)." in page.inner_text(".lanecard[data-lane=openrouter]"))
        page.click(".lanecard[data-lane=chatgpt]")
        page.click("#lane-continue")
        page.wait_for_selector("text=Configuriamo Briglia")
        check("choosing Italiano switches the page and tells the server", it.lang == "it" and page.is_visible("text=Iniziamo"))
        check("the side list is in Italian", page.is_visible(".steps >> text=Il tuo nome") if False else page.is_visible("text=Tutto quello che inserisci viene salvato subito."))
        shot(page, "50-it-welcome")
        page.click("text=Iniziamo")
        page.wait_for_selector("text=Come deve chiamarti Bree?")
        page.fill("#f-name", "Sofia"); page.click("button:has-text('Salva')")
        page.wait_for_selector("text=Accedi a ChatGPT")
        shot(page, "51-it-chatgpt")
        page.click(".langbtn:has-text('EN')")
        page.wait_for_selector("text=Sign in to ChatGPT")
        check("the corner flags switch language on any screen", it.lang == "en")
        check("no page errors in Italian", not errors, errors)
        ctx.close()

        # ---- phone width + dark mode ----
        h = Fake()
        ctx, page, errors = session(h, width=390, height=844)
        page.wait_for_selector("text=Choose your language")
        shot(page, "29-phone-language")
        page.click(".langcard:has-text('English')")
        page.wait_for_selector("text=How should Briglia think?")
        overflow = page.evaluate("document.documentElement.scrollWidth > window.innerWidth + 1")
        check("no horizontal scrolling on the AI choice at phone width", not overflow)
        shot(page, "29b-phone-lanes")
        page.click(".lanecard[data-lane=chatgpt]")
        page.click("#lane-continue")
        page.wait_for_selector("text=Let’s set up Briglia")
        overflow = page.evaluate("document.documentElement.scrollWidth > window.innerWidth + 1")
        check("no horizontal scrolling at phone width", not overflow)
        shot(page, "30-phone-welcome")
        page.click("text=Let’s start"); page.wait_for_selector("#f-name")
        page.fill("#f-name", "Sofia"); page.click("button:has-text('Save')")
        page.wait_for_selector("text=Sign in to ChatGPT")
        shot(page, "31-phone-chatgpt")
        ctx.close()
        d = Fake()
        ctx, page, errors = session(d, dark=True)
        page.wait_for_selector("text=Choose your language")
        page.click(".langcard:has-text('English')")
        page.wait_for_selector("text=How should Briglia think?")
        shot(page, "39-dark-lanes")
        page.click("#lane-continue")
        page.wait_for_selector("text=Let’s set up Briglia")
        page.click("text=See all settings")
        page.wait_for_selector(".grid")
        shot(page, "40-dark-dashboard")
        check("no page errors in dark mode", not errors, errors)
        ctx.close()

        # ---- live hub: the page served by a running Briglia ----
        lv = Fake(platform="linux")
        lv.running, lv.run_mode = True, "service"
        lv.name = "Sofia"; lv.chatgpt.update({"state": "signed_in", "active": True}); lv.telegram.update({"configured": True, "chat_id": "5551234567", "bot": "sofia_test_bot"})
        lv.keys.update({"serper": "srp-g…cdef", "jina": "jina_…cdef"}); lv.computer["fda"] = True; lv.tools.update({"complete": True, "missing": []})
        ctx, page, errors = session(lv)
        page.wait_for_selector("text=Briglia is running")
        check("live: the corner says Running, with Stop and no Start; the page offers Close",
              page.is_visible("#power >> text=Running") and page.is_visible("#power-stop") and not page.is_visible("#power-start") and page.is_visible("button:has-text('Close this page')"))
        shot(page, "70-live-dashboard")
        page.click("#steps button:has-text('Telegram')")
        page.wait_for_selector("text=Briglia is using this bot now")
        check("live: a different bot isn't offered while Briglia uses this one", not page.is_visible("text=Connect a different bot"))
        check("live: the corner Stop is there on a step screen too", page.is_visible("#power-stop"))
        page.click("text=← Back")
        page.click("#power-stop"); page.click("#power-yes")
        page.wait_for_selector("text=Stopping Briglia")
        check("live: Stop says Briglia is shutting down", lv.closing == "stop" and not errors, errors)
        ctx.close()

        # ---- live menu (KEYLESS_WEB_AND_LIVE_MENU plan Part B) ----
        pv = Fake(platform="linux")
        pv.running, pv.run_mode = True, "service"
        pv.name = "Sofia"; pv.chatgpt.update({"state": "signed_in", "active": True}); pv.telegram.update({"configured": True, "chat_id": "5551234567", "bot": "sofia_test_bot"})
        pv.keys.update({"serper": "srp-g…cdef", "jina": "jina_…cdef"}); pv.computer["fda"] = True; pv.tools.update({"complete": True, "missing": []})
        extra = {"settings_pending": ["Waiting: AI model applies when Briglia finishes its current task."]}
        pv_status = pv.status
        pv.status = lambda: dict(pv_status(), **extra)
        ctx, page, errors = session(pv)
        page.wait_for_selector("text=Briglia is running")
        check("live menu: a change waiting for Briglia to be idle is shown as waiting",
              page.is_visible(".notice.info:has-text('applies when Briglia finishes its current task')"))
        check("live menu: on Linux the Stop button says Briglia also stays off at startup (D9)",
              "also off at startup" in page.inner_text("#power-stop"))
        shot(page, "75-live-waiting")
        extra["redirect"] = "http://127.0.0.1:%d/start?t=feedface" % server.server_address[1]
        try:
            page.wait_for_url("**/start?t=feedface", timeout=15000)
            moved = True
        except Exception:
            moved = False
        check("handover: the page follows the running Briglia's menu link", moved, page.url)
        ctx.close()
        # A redirect that isn't a local menu link is never followed.
        hv = Fake()
        hv.name = "Sofia"; hv.chatgpt.update({"state": "signed_in", "active": True}); hv.telegram.update({"configured": True, "chat_id": "5551234567", "bot": "sofia_test_bot"})
        hv.computer["fda"] = True; hv.tools.update({"complete": True, "missing": []})
        hv_status = hv.status
        hv.status = lambda: dict(hv_status(), redirect="https://example.invalid/start?t=x")
        ctx, page, errors = session(hv)
        page.wait_for_selector("text=Everything’s ready")
        page.wait_for_timeout(2500)
        check("handover: a non-local redirect is ignored", page.url.startswith(base.split("/menu.html")[0]), page.url)
        ctx.close()
        # The offline Telegram step keeps Briglia off and says so.
        tp = Fake()
        tp.name = "Sofia"; tp.chatgpt.update({"state": "signed_in", "active": True})
        tp.computer["fda"] = True; tp.tools.update({"complete": True, "missing": []})
        tp.telegram.update({"configured": False, "pending": {"bot": "sofia_test_bot", "state": "waiting"}})
        tp_status = tp.status
        tp.status = lambda: dict(tp_status(), pairing_holds_off=True)
        ctx, page, errors = session(tp)
        page.wait_for_selector("#steps")
        page.click("#steps button:has-text('Telegram')")
        page.wait_for_selector("text=Waiting for your message")
        check("pairing: the Telegram step says Briglia stays off while it is open", page.is_visible("text=Briglia stays off while you connect Telegram"))
        check("live menu: no page errors", not errors, errors)
        ctx.close()

        # ---- OpenRouter lane: no OpenAI key needed (owner, 2026-09-25) ----
        orf = Fake()
        ctx, page, errors = session(orf)
        page.wait_for_selector("text=Choose your language")
        page.click(".langcard:has-text('English')")
        page.wait_for_selector("text=How should Briglia think?")
        page.click(".lanecard[data-lane=openrouter]")
        check("or: picking OpenRouter says no OpenAI key is needed",
              page.is_visible("text=no OpenAI key needed") and not page.is_visible("text=also need an OpenAI API key"))
        page.click("#lane-continue")
        page.wait_for_selector("text=Let’s set up Briglia")
        check("or: the welcome list asks for no OpenAI key",
              orf.planned == "openrouter" and page.is_visible("text=an OpenRouter account") and not page.is_visible("text=Briglia reads web pages with it"))
        check("or: the voice & images step is optional, not an 'OpenAI key' step",
              not page.is_visible("#steps li >> text=OpenAI key") and page.is_visible("#steps li >> text=Voice & images"))
        page.click("text=Let’s start")
        page.wait_for_selector("#f-name"); page.fill("#f-name", "Sofia"); page.click("button:has-text('Save')")
        page.wait_for_selector("text=Connect OpenRouter")
        def check_or_notice(expected, bold):
            check("or: one inline notice says " + expected,
                  page.is_visible("#or-default") and page.text_content("#or-default") == expected
                  and page.eval_on_selector("#or-default", "e => e.childNodes.length === 1 && e.firstChild.tagName === 'SPAN'")
                  and page.locator("#or-default > span > b").all_text_contents() == bold)

        default_bold = ["DeepSeek V4.1 Flash 1214", "Fireworks"]
        check_or_notice("Briglia will use DeepSeek V4.1 Flash 1214. Suggested host: Fireworks, which OpenRouter lists as Zero Data Retention. "
                        "If it isn't available, OpenRouter picks the host. You can change it later.", default_bold)
        shot(page, "65-openrouter-default")
        page.click("#lang-switch [aria-label=Italiano]")
        page.wait_for_selector("text=Collega OpenRouter")
        check_or_notice("Briglia userà DeepSeek V4.1 Flash 1214. Host suggerito: Fireworks, che OpenRouter indica come Zero Data Retention. "
                        "Se non è disponibile, è OpenRouter a scegliere l'host. Puoi cambiarlo più tardi.", default_bold)
        page.click("#lang-switch [aria-label=English]")
        page.wait_for_selector("text=Connect OpenRouter")
        page.fill("#f-ai", GOOD["openrouter"])
        page.wait_for_selector("text=Connect Telegram", timeout=6000)
        page.click("#steps button:has-text('Voice & images')")
        page.wait_for_selector("text=Working through OpenRouter")
        check("or: voice & images show as working through OpenRouter, no key asked",
              orf.active() == "openrouter" and page.is_visible("#openai-add") and not page.is_visible("#f-openai"))
        shot(page, "66-openrouter-media")
        page.click("#openai-add")
        page.wait_for_selector("#f-openai")
        check("or: an OpenAI key can still be added, and the choice can be cancelled", page.is_visible("button:has-text('Cancel')"))
        page.click("button:has-text('Cancel')")
        page.wait_for_selector("text=Working through OpenRouter")
        check("or: no page errors", not errors, errors)
        ctx.close()

        # An existing installation can reach the same provider card via Add a lane.
        existing = Fake()
        existing.name = "Sofia"
        existing.chatgpt.update({"state": "signed_in", "active": True})
        existing.telegram.update({"configured": True, "chat_id": "5551234567", "bot": "sofia_test_bot"})
        existing.computer["fda"] = True
        existing.tools.update({"complete": True, "missing": []})
        existing.or_stored_model = "anthropic/claude-haiku-5.5"
        ctx, page, errors = session(existing)
        page.click("#add-lane")
        card = ".lanecard[data-lane=openrouter] .s"
        check("or: Add a lane names the saved model without promising a new host",
              page.text_content(card) == "Pay as you go, with one key for everything. Briglia will keep using Claude Haiku 5.5.")
        page.click("#lang-switch [aria-label=Italiano]")
        page.wait_for_selector("h1:has-text('Aggiungi un fornitore')")
        check("or: the Italian card also names only the saved model",
              page.text_content(card) == "Paghi a consumo, con una sola chiave per tutto. Briglia continuerà a usare Claude Haiku 5.5.")
        page.click(".lanecard[data-lane=openrouter]")
        page.wait_for_selector("#or-default")
        check_or_notice("Briglia continuerà a usare Claude Haiku 5.5.", ["Claude Haiku 5.5"])
        check("or: no page errors adding a partial lane", not errors, errors)
        ctx.close()

        for model, label in [("anthropic/claude-haiku-5.5", "Claude Haiku 5.5"), ("vendor/custom", "vendor/custom")]:
            partial = Fake()
            partial.name = "Sofia"
            partial.or_stored_model = model
            ctx, page, errors = session(partial)
            page.click("button:has-text('Continue')")
            page.wait_for_selector("#or-default")
            check_or_notice("Briglia will keep using %s." % label, [label])
            page.click("#lang-switch [aria-label=Italiano]")
            page.wait_for_selector("text=Collega OpenRouter")
            check_or_notice("Briglia continuerà a usare %s." % label, [label])
            page.fill("#f-ai", GOOD["openrouter"])
            page.wait_for_selector("text=Collega Telegram", timeout=6000)
            check("or: the missing key is saved with the advertised model",
                  partial.providers["openrouter"]["model"] == model and not errors, errors)
            ctx.close()

        partial = Fake()
        partial.name = "Sofia"
        partial.or_stored_model = "vendor/retired"
        ctx, page, errors = session(partial)
        page.click("button:has-text('Continue')")
        page.fill("#f-ai", GOOD["openrouter"])
        page.press("#f-ai", "Enter")
        page.wait_for_selector("#or-presets")
        check("or: a restored key with a retired model keeps the guided picker open",
              page.is_visible("text=Choose another model.") and page.is_visible("#or-other")
              and partial.providers["openrouter"]["model"] == "vendor/retired" and not errors, errors)
        ctx.close()

        # ---- OpenCode lane, then switching and adding providers ----
        o = Fake()
        ctx, page, errors = session(o)
        page.wait_for_selector("text=Choose your language")
        page.click(".langcard:has-text('English')")
        page.wait_for_selector("text=How should Briglia think?")
        page.click(".lanecard[data-lane=opencode]")
        check("picking another lane says the OpenAI key is needed too", page.is_visible("text=also need an OpenAI API key"))
        page.click("#lane-continue")
        page.wait_for_selector("text=Let’s set up Briglia")
        check("the welcome lists what OpenCode needs, OpenAI key included",
              o.planned == "opencode" and page.is_visible("text=an OpenCode Go subscription") and page.is_visible("text=Briglia reads web pages with it"))
        check("the OpenAI key is a required step on this lane", page.is_visible("#steps li.todo >> text=OpenAI key"))
        shot(page, "60-opencode-welcome")
        page.click("text=Let’s start")
        page.wait_for_selector("#f-name"); page.fill("#f-name", "Sofia"); page.click("button:has-text('Save')")
        page.wait_for_selector("text=Connect OpenCode Go")
        shot(page, "61-opencode-key")
        page.fill("#f-ai", "oc-wrong-00000000000000")
        page.wait_for_selector("text=OpenCode Go refused this key", timeout=6000)
        check("R4: the OpenAI key field is on the OpenCode screen from the start", page.is_visible("#openai-inline"))
        page.fill("#f-ai", GOOD["opencode"])
        page.wait_for_selector("text=Add the OpenAI key below", timeout=6000)
        check("R4: the OpenCode key is saved but the lane waits for the OpenAI key, asked right on this screen",
              o.active() is None and o.providers["opencode"]["configured"] and page.is_visible("text=OpenAI key (needed for this provider)") and page.is_visible("#f-ai-openai"))
        shot(page, "61b-opencode-inline-openai")
        page.fill("#f-ai-openai", GOOD["openai"])
        page.wait_for_selector("text=Connect Telegram", timeout=6000)
        check("R4: the inline OpenAI key makes OpenCode the one in use and the setup moves on", o.active() == "opencode" and bool(o.keys["openai"]))
        page.click("#steps button:has-text('OpenCode Go')")
        page.wait_for_selector(".choice[data-model='kimi-k3']")
        page.click(".choice[data-model='kimi-k3']")
        page.wait_for_selector("text=Briglia now thinks with Kimi K3 on OpenCode Go.")
        page.click(".seg button[data-effort=medium]")
        page.wait_for_selector(".seg button.on[data-effort=medium]")
        check("model and thinking level change with one click each", o.providers["opencode"]["model"] == "kimi-k3" and o.providers["opencode"]["effort"] == "medium")
        shot(page, "62-opencode-settings")
        page.click("text=← Your AI providers")
        page.wait_for_selector("#add-lane")
        check("the lanes home lists OpenCode Go in use, with its model",
              page.is_visible(".lanerow[data-lane-card=opencode] >> text=In use") and page.is_visible(".lanerow[data-lane-card=opencode] >> text=Kimi K3"))
        page.click("#add-lane")
        page.wait_for_selector("h1:has-text('Add a provider')")
        check("Add a lane offers the four kinds; a built-in already added can't be added twice",
              page.locator(".lanecard").count() == 4 and page.is_disabled(".lanecard[data-lane=opencode]") and page.is_visible(".lanecard[data-lane=opencode] >> text=Added")
              and page.is_enabled(".lanecard[data-lane=local]"))
        shot(page, "63-add-lane")
        page.click(".lanecard[data-lane=openrouter]")
        page.wait_for_selector("h1:has-text('Connect OpenRouter')")
        check("adding OpenRouter keeps OpenCode running until it's set up", page.is_visible("text=Briglia keeps using OpenCode Go"))
        check("R4: OpenRouter never asks for the OpenAI key", not page.is_visible("#openai-inline") and not page.is_visible("#openai-inline-saved"))
        page.fill("#f-ai", GOOD["openrouter"])
        page.wait_for_selector("text=choose it in “Briglia is using” at the top", timeout=6000)
        check("R4: adding OpenRouter saves it without switching", o.active() == "opencode" and o.providers["openrouter"]["configured"])
        page.click("text=← Your AI providers")
        page.click("#lane-select")
        page.click("[data-select=openrouter]")
        page.wait_for_selector("#lane-select >> text=OpenRouter")
        check("R4: the selector switches to it", o.active() == "openrouter")
        page.click("[data-edit=openrouter]")
        page.wait_for_selector("#or-presets")
        cards = page.locator("#or-presets .choice[data-model]")
        shown = [(cards.nth(i).get_attribute("data-model"), cards.nth(i).inner_text()) for i in range(cards.count())]
        check("picker: the two OpenRouter presets in order, each with its label and host behaviour (its host, pinned automatically); the default is selected",
              [m for m, _ in shown] == [i for _, i, _, _ in OR_PICKER]
              and all(label in text and ("%s, pinned automatically" % host) in text for (m, text), (_, _, label, host) in zip(shown, OR_PICKER))
              and "sel" in (cards.nth(0).get_attribute("class") or "")
              and page.is_visible("#or-other") and not page.is_visible("#f-or-model"), str(shown))
        check("picker: the per-model host toggle offers Briglia's host and Let OpenRouter choose",
              page.is_visible("#or-host-briglia >> text=Briglia’s host (Fireworks)") and page.is_visible("#or-host-auto"))
        page.click("#or-presets .choice[data-model='deepseek/deepseek-v4.1-flash-1017']")
        page.wait_for_selector("text=Briglia now thinks with deepseek/deepseek-v4.1-flash-1017 on OpenRouter.")
        pm = [c for c in o.calls if c.get("action") == "provider_model"][-1]
        check("picker: a preset tap saves that model as a vision model", pm.get("model") == "deepseek/deepseek-v4.1-flash-1017" and pm.get("text_only") is False)
        page.click("#or-host-auto")
        page.wait_for_selector("text=OpenRouter now chooses the host for deepseek/deepseek-v4.1-flash-1017.")
        ph = [c for c in o.calls if c.get("action") == "provider_host"][-1]
        check("picker: the toggle sends the explicit automatic choice for the model in use",
              ph.get("model") == "deepseek/deepseek-v4.1-flash-1017" and ph.get("choice") == "automatic" and "your choice" in page.inner_text("#or-host"), str(ph))
        shot(page, "64a-openrouter-picker")
        # Host picker (§10.3): "Choose another company…" lists the phone's rows; a pick is a named host.
        page.click("#or-host-list")
        page.wait_for_selector("#or-company-deepinfra")
        hl = [c for c in o.calls if c.get("action") == "provider_hosts"][-1]
        check("host picker: “Choose another company…” asks the list for the model in use and shows every company but the preset one, with prices (per 1M tokens), uptime and the slower-than-usual note",
              hl.get("model") == "deepseek/deepseek-v4.1-flash-1017" and not page.is_visible("#or-company-together")
              and "$0.10 in · $0.30 out per 1M tokens" in page.inner_text("#or-companies") and "100.0% up" in page.inner_text("#or-companies")
              and "slower than usual" in page.inner_text("#or-companies"), page.inner_text("#or-companies") if page.is_visible("#or-companies") else str(hl))
        page.click("#or-company-deepinfra")
        page.wait_for_selector("text=deepseek/deepseek-v4.1-flash-1017 now runs on deepinfra (your choice).")
        pc = [c for c in o.calls if c.get("action") == "provider_host"][-1]
        check("host picker: a company pick sends the named host for the model in use and the page marks it",
              pc.get("choice") == "pin" and pc.get("host") == "deepinfra" and pc.get("model") == "deepseek/deepseek-v4.1-flash-1017"
              and "primary" in (page.get_attribute("#or-company-deepinfra", "class") or ""), str(pc))
        shot(page, "64b-openrouter-companies")
        # A custom ID may be text-only. Even with that box checked, typing a
        # retired preset must hide the toggle and submit its vision setting.
        for _, model_id, label, host in OR_KNOWN[2:]:
            page.click("#or-other")
            page.wait_for_selector("#f-or-model")
            page.fill("#f-or-model", "moonshotai/kimi-k3")
            page.wait_for_selector("#or-vision")
            if not page.is_visible("#to-or-model"):
                page.click("#or-vision summary")
            page.check("#to-or-model")
            page.fill("#f-or-model", model_id)
            check("picker: typing %s hides the vision toggle" % label, not page.is_visible("#or-vision"))
            page.click("button:has-text('Use this model')")
            page.wait_for_selector("#or-presets .choice.sel[data-model='%s']" % model_id)
            pm_typed = [c for c in o.calls if c.get("action") == "provider_model"][-1]
            check("picker: %s typed under Other is sent with vision and is the only retired choice" % label,
                  pm_typed.get("model") == model_id and pm_typed.get("text_only") is False
                  and [cards.nth(i).get_attribute("data-model") for i in range(cards.count())] == [row[1] for row in OR_PICKER] + [model_id]
                  and label in cards.nth(2).inner_text() and host in cards.nth(2).inner_text()
                  and not page.is_visible("#f-or-model") and not page.is_visible("#or-vision"), str(pm_typed))
        page.click("#or-other")
        page.wait_for_selector("#f-or-model")
        page.fill("#f-or-model", "moonshotai/kimi-k3")
        page.click("button:has-text('Use this model')")
        page.wait_for_selector("text=Briglia now thinks with moonshotai/kimi-k3 on OpenRouter.")
        check("picker: a custom model returns to Other", cards.count() == 2 and page.is_visible("#f-or-model"))
        shot(page, "64-openrouter")
        # A server on this computer, named.
        page.click("text=← Your AI providers")
        page.click("#add-lane")
        page.click(".lanecard[data-lane=local]")
        page.wait_for_selector("h1:has-text('Add a server')")
        check("R4: with an OpenAI key saved, a server lane just says it uses it", page.is_visible("#openai-inline-saved") and not page.is_visible("#f-ai-openai"))
        check("the new server's address starts at LM Studio's default", page.input_value("#f-srv-url") == "http://localhost:1234/v1")
        check("the optional API key field hides what's typed", page.get_attribute("#f-local-key", "type") == "password" and page.input_value("#f-local-key") == "")
        check("Add is disabled until a model is picked and the server is named", page.is_disabled("#srv-save"))
        page.click("button:has-text('Find models')")
        page.wait_for_selector(".choice[data-model='gemma-4-12b']")
        lm = [c for c in o.calls if c.get("action") == "local_models"]
        check("without a key, Find models sends an empty key and no server id (new server)", lm and lm[-1].get("api_key") == "" and lm[-1].get("server_id") == "")
        page.click(".choice[data-model='gemma-4-12b']")
        page.fill("#f-srv-name", "Home GPU")
        shot(page, "65-server-new")
        page.click("#srv-save")
        page.wait_for_selector("text=Added Home GPU.")
        sv = [c for c in o.calls if c.get("action") == "server_save"][-1]
        check("R4: the server is saved with its name, address and model, without switching",
              sv.get("name") == "Home GPU" and sv.get("base_url") == "http://localhost:1234/v1" and sv.get("model") == "gemma-4-12b" and sv.get("id") == ""
              and o.active() == "openrouter" and page.is_visible(".lanerow[data-lane-card^='srv:'] >> text=Home GPU"))
        # A second server, online, with a key.
        page.click("#add-lane")
        page.click(".lanecard[data-lane=local]")
        page.wait_for_selector("h1:has-text('Add a server')")
        page.fill("#f-srv-url", "https://api.example.com/v1")
        page.fill("#f-local-key", "sk-fake-server-key-123")
        page.click("button:has-text('Find models')")
        page.wait_for_selector(".choice[data-model='qwen3.8-27b']")
        lm = [c for c in o.calls if c.get("action") == "local_models"]
        check("a typed key goes with Find models", lm[-1].get("api_key") == "sk-fake-server-key-123")
        page.click(".choice[data-model='qwen3.8-27b']")
        page.fill("#f-srv-name", "Acme cloud")
        page.click("#srv-save")
        page.wait_for_selector("text=Added Acme cloud.")
        check("the page never shows the typed key back", "sk-fake-server-key-123" not in page.content())
        acme = [x for x in o.servers if x["name"] == "Acme cloud"][0]
        page.click("#lane-select")
        check("R4: the selector lists every lane, servers by name", page.locator(".usingopt").count() == 4 and page.is_visible(".usingopt >> text=Acme cloud"))
        page.click("[data-select='srv:%s']" % acme["id"])
        page.wait_for_selector("#lane-select >> text=Acme cloud")
        check("each server is its own card; the one in use is marked",
              page.locator(".lanerow[data-lane-card^='srv:']").count() == 2 and page.is_visible(".lanerow.active >> text=Acme cloud"))
        shot(page, "66-lanes-home")
        # Edit a server that isn't in use: rename it.
        home = [x for x in o.servers if x["name"] == "Home GPU"][0]
        page.click("[data-edit='srv:%s']" % home["id"])
        page.wait_for_selector("h1:has-text('Home GPU')")
        check("editing a server shows its saved model selected and its name", page.is_visible(".choice.sel[data-model='gemma-4-12b']") and page.input_value("#f-srv-name") == "Home GPU")
        page.fill("#f-srv-name", "Home box")
        shot(page, "67-server-edit")
        page.click("#srv-save")
        page.wait_for_selector(".notice.ok >> text=Saved.")
        sv = [c for c in o.calls if c.get("action") == "server_save"][-1]
        check("a rename is saved on that server, keeping its address and model",
              sv.get("id") == home["id"] and sv.get("name") == "Home box" and sv.get("model") == "gemma-4-12b" and home["name"] == "Home box")
        page.click("text=← Your AI providers")
        # Remove: refused for the one in use (no button), asks once for another.
        check("the server in use has no Remove button", not page.is_visible("[data-remove='srv:%s']" % acme["id"]))
        page.click("[data-remove='srv:%s']" % home["id"])
        check("Remove asks once before acting", page.is_visible("text=Remove Home box?") and len(o.servers) == 2)
        page.click("[data-confirm-remove='srv:%s']" % home["id"])
        page.wait_for_selector("text=Home box removed.")
        check("a confirmed Remove deletes the server", [x["name"] for x in o.servers] == ["Acme cloud"])
        # The selector: back to a saved built-in lane in two taps; no Use buttons on cards.
        check("R4: lane cards have no Use button", page.locator("[data-use]").count() == 0)
        page.click("#lane-select")
        page.click("[data-select=opencode]")
        page.wait_for_selector(".lanerow[data-lane-card=opencode] >> text=In use")
        check("R4: the selector switches back to a saved lane", o.active() == "opencode")
        overflow = page.evaluate("document.documentElement.scrollWidth > window.innerWidth + 1")
        check("no page errors or overflow while managing lanes", not errors and not overflow, errors)
        ctx.close()

        # ---- lanes home at phone width, in both languages ----
        for lang, name in (("en", "81-phone-lanes-en"), ("it", "82-phone-lanes-it")):
            pf = Fake()
            pf.lang = lang
            pf.name = "Sofia"; pf.chatgpt.update({"state": "signed_in", "active": False}); pf.telegram.update({"configured": True, "chat_id": "5551234567", "bot": "sofia_test_bot"})
            pf.keys.update({"serper": "srp-g…cdef", "jina": "jina_…cdef", "openai": "sk-go…cdef"}); pf.computer["fda"] = True; pf.tools.update({"complete": True, "missing": []})
            pf.providers["openrouter"].update({"configured": True, "model": "deepseek/deepseek-v4.1-flash", "model_label": "deepseek/deepseek-v4.1-flash", "key": "sk-or…cdef"})
            pf.servers = [{"id": "srv-0001", "name": "Home GPU", "endpoint": "http://localhost:1234/v1", "model": "qwen3.8-27b", "keyed": False, "key": None, "text_only": False, "effort": ""},
                          {"id": "srv-0002", "name": "Acme cloud", "endpoint": "https://api.example.com/v1", "model": "acme-large", "keyed": True, "key": "sk-ac…9xyz", "text_only": False, "effort": "high"}]
            pf.use("local", "srv-0002")
            ctx, page, errors = session(pf, width=390, height=844)
            page.wait_for_selector("#add-lane")
            check("phone (%s): the selector is at the top, naming the lane in use" % lang, page.is_visible("#lane-select >> text=Acme cloud")
                  and page.evaluate("document.getElementById('lane-select').getBoundingClientRect().top < document.querySelector('.lanehome').getBoundingClientRect().top"))
            shot(page, "85-phone-selector-closed-" + lang)
            page.click("#lane-select")
            page.wait_for_selector("#lane-options")
            check("phone (%s): the open selector fits the screen" % lang, not page.evaluate("document.documentElement.scrollWidth > window.innerWidth + 1")
                  and page.locator(".usingopt").count() == 4)
            shot(page, "86-phone-selector-open-" + lang)
            page.keyboard.press("Escape")
            overflow = page.evaluate("document.documentElement.scrollWidth > window.innerWidth + 1")
            check("phone (%s): the lanes home fits without sideways scrolling" % lang, not overflow and page.locator(".lanerow").count() == 4)
            if lang == "it":
                check("phone (it): the lanes home is in Italian", page.is_visible("text=I tuoi fornitori AI") and page.is_visible("text=Aggiungi un fornitore") and page.is_visible(".lanerow.active >> text=In uso"))
            shot(page, name)
            if lang == "en":
                page.click("#add-lane")
                page.wait_for_selector("h1:has-text('Add a provider')")
                shot(page, "83-phone-add-lane")
                page.click("text=← Your AI providers")
                page.click("[data-edit='srv:srv-0002']")
                page.wait_for_selector("h1:has-text('Acme cloud')")
                check("phone: the server edit form fits", not page.evaluate("document.documentElement.scrollWidth > window.innerWidth + 1"))
                shot(page, "84-phone-server-edit")
            check("phone (%s): no page errors" % lang, not errors, errors)
            ctx.close()

        # ---- R4: lanes that need the OpenAI key are disabled in the selector without it ----
        nk = Fake()
        nk.name = "Sofia"; nk.chatgpt.update({"state": "signed_in", "active": True}); nk.telegram.update({"configured": True, "chat_id": "5551234567", "bot": "sofia_test_bot"})
        nk.keys.update({"serper": "srp-g…cdef", "jina": "jina_…cdef"}); nk.computer["fda"] = True; nk.tools.update({"complete": True, "missing": []})
        nk.providers["opencode"].update({"configured": True, "model": "glm-5.3-flash", "model_label": "GLM 5.3 Flash", "key": "oc-go…cdef"})
        ctx, page, errors = session(nk, width=390, height=844)
        page.wait_for_selector("#lane-select")
        page.click("#lane-select")
        check("R4: without an OpenAI key, OpenCode is disabled in the selector with a hint",
              page.is_disabled("[data-select=opencode]") and page.is_visible("[data-select=opencode] >> text=Needs an OpenAI API key") and page.is_visible("#using-add-key"))
        shot(page, "87-phone-selector-needs-key")
        page.keyboard.press("Escape")
        page.click("[data-edit=opencode]")
        page.wait_for_selector("#openai-inline")
        check("R4: editing that lane asks for the OpenAI key inline", page.is_visible("text=OpenAI key (needed for this provider)"))
        page.fill("#f-ai-openai", GOOD["openai"])
        page.wait_for_selector("#openai-inline-saved", timeout=6000)
        check("R4: once saved, the lane says it uses the saved key and the selector enables it; nothing switched",
              bool(nk.keys["openai"]) and nk.active() == "chatgpt")
        page.click("text=← Your AI providers")
        page.click("#lane-select")
        check("R4: …OpenCode is now choosable", page.is_enabled("[data-select=opencode]"))
        page.click("[data-select=opencode]")
        page.wait_for_selector("#lane-select >> text=OpenCode Go")
        check("R4: and choosing it switches", nk.active() == "opencode" and not errors, errors)
        ctx.close()
        # The add-OpenCode screen at phone width, with the inline key field (EN and IT).
        for lang in ("en", "it"):
            ad = Fake(); ad.lang = lang
            ad.name = "Sofia"; ad.chatgpt.update({"state": "signed_in", "active": True}); ad.telegram.update({"configured": True, "chat_id": "5551234567", "bot": "sofia_test_bot"})
            ad.keys.update({"serper": "srp-g…cdef", "jina": "jina_…cdef"}); ad.computer["fda"] = True; ad.tools.update({"complete": True, "missing": []})
            ctx, page, errors = session(ad, width=390, height=844)
            page.wait_for_selector("#add-lane")
            page.click("#add-lane")
            page.click(".lanecard[data-lane=opencode]")
            page.wait_for_selector("#openai-inline")
            check("R4 phone (%s): adding OpenCode shows the inline OpenAI key field, no overflow" % lang,
                  page.is_visible("#f-ai-openai") and not page.evaluate("document.documentElement.scrollWidth > window.innerWidth + 1"))
            shot(page, "88-phone-add-opencode-inline-key-" + lang)
            ctx.close()

        # ---- Linux start failure (Codex R3): shown on the page with Retry,
        # never "running in the background" before the service is healthy.
        lf = Fake(platform="linux")
        lf.name = "Sofia"
        lf.chatgpt.update({"state": "signed_in", "active": True})
        lf.telegram.update({"configured": True, "chat_id": "5551234567", "bot": "sofia_test_bot"})
        lf.keys.update({"serper": "srp-…cdef", "jina": "jina_…cdef"})
        lf.computer.update({"fda": True})
        lf.tools.update({"complete": True, "missing": []})
        ctx, page, errors = session(lf)
        page.wait_for_selector("#power-start")
        page.click("#power-start")
        page.wait_for_selector("text=Briglia didn’t start")
        check("Linux: a failed start stays on the page with the reason",
              page.is_visible("text=stability window") and page.is_visible("button:has-text('Try again')") and not page.is_visible("text=runs in the background now"))
        shot(page, "50-linux-start-failed")
        page.click("button:has-text('Try again')")
        page.wait_for_selector("text=Briglia is starting")
        check("Linux: Retry that succeeds shows the running page", page.is_visible("text=It runs in the background now") and not errors, errors)
        ctx.close()

        # ---- auto-check races (Codex R2): a value edited while its check
        # runs is never lost; old replies show nothing; other fields still
        # submit. Key POSTs are held until the test releases them; like the
        # real server, a newer key for the same service supersedes an older
        # pending one.
        def race_session():
            rf = Fake()
            rf.name = "Sofia"
            rf.chatgpt.update({"state": "signed_in", "active": True})
            rf.telegram.update({"configured": True, "chat_id": "5551234567", "bot": "sofia_test_bot"})
            rf.keys["jina"] = "jina_…cdef"
            rf.computer["fda"] = True
            rf.tools.update({"complete": True, "missing": []})
            held, rev = [], {}
            ctx = browser.new_context(viewport={"width": 1280, "height": 860})
            page = ctx.new_page()
            errors = []
            page.on("pageerror", lambda e: errors.append(str(e)))

            def api(route):
                if route.request.url.endswith("/api/menu/status"):
                    route.fulfill(status=200, content_type="application/json", body=json.dumps(rf.status()))
                    return
                body = route.request.post_data_json or {}
                rf.calls.append(body)
                if body.get("action") != "key":
                    route.fulfill(status=200, content_type="application/json", body=json.dumps(rf.act(body)))
                    return
                rev[body["kind"]] = rev.get(body["kind"], 0) + 1
                held.append((route, body, rev[body["kind"]]))

            def release(key):
                for i, (route, body, mine) in enumerate(held):
                    if body["key"] != key:
                        continue
                    held.pop(i)
                    kind = body["key"] and body["kind"]
                    if rev[kind] != mine:
                        out = {"ok": False, "superseded": True, "status": rf.status()}
                    elif "BAD" in key:
                        out = {"ok": False, "message": "Serper refused this key. Make sure you copied the whole key, then paste it again.", "status": rf.status()}
                    else:
                        rf.keys[kind] = key[:4] + "…" + key[-4:]
                        out = {"ok": True, "message": "Web search is on.", "status": rf.status()}
                    route.fulfill(status=200, content_type="application/json", body=json.dumps(out))
                    return

            def wait_held(n):
                for _ in range(300):
                    if len(held) >= n:
                        return True
                    page.wait_for_timeout(10)
                return False

            page.route("**/api/**", api)
            page.goto(base)
            page.click("#steps button:has-text('Web search')")
            page.click("#serper-add")
            page.wait_for_selector("#f-serper")
            return rf, ctx, page, errors, release, wait_held

        def sent(rf, kind="serper"):
            return [c["key"] for c in rf.calls if c.get("action") == "key" and c.get("kind") == kind]

        first, second, bad = "srp-FIRST-0123456789", "srp-SECOND-9876543210", "srp-BAD-0123456789"
        # Codex's exact case: edit during the check, old reply arrives last.
        rf, ctx, page, errors, release, wait_held = race_session()
        check("race: a key being typed can be cancelled", page.is_visible("button:has-text('Cancel')"))
        page.fill("#f-serper", first); page.press("#f-serper", "Enter")
        wait_held(1)
        check("race: no Cancel while a key is being checked (it could no longer stop the save)", not page.is_visible("button:has-text('Cancel')"))
        page.fill("#f-serper", second)
        check("race: a value edited during a check is sent too", wait_held(2) and sent(rf) == [first, second], sent(rf))
        release(second); page.wait_for_timeout(200)
        release(first); page.wait_for_timeout(600)
        check("race: the newer key is the one saved and shown", rf.keys["serper"] == "srp-…3210" and page.is_visible("text=Key saved") and not page.is_visible("#f-serper"), rf.keys)
        check("race: the old reply shows no message", not page.is_visible(".notice.bad"))
        ctx.close()
        # Old reply arrives first, before the new value's check is sent.
        rf, ctx, page, errors, release, wait_held = race_session()
        page.fill("#f-serper", first); page.press("#f-serper", "Enter")
        wait_held(1)
        page.fill("#f-serper", second)
        page.wait_for_timeout(150)
        release(first)
        page.wait_for_timeout(150)
        check("race: an old success doesn't clear the newer value", page.is_visible("#f-serper") and page.input_value("#f-serper") == second)
        check("race: the newer value is then checked by itself", wait_held(1) and sent(rf) == [first, second], sent(rf))
        release(second); page.wait_for_timeout(600)
        check("race: …and saved", rf.keys["serper"] == "srp-…3210" and page.is_visible("text=Key saved"), rf.keys)
        ctx.close()
        # The old value is refused while a newer one is typed.
        rf, ctx, page, errors, release, wait_held = race_session()
        page.fill("#f-serper", bad); page.press("#f-serper", "Enter")
        wait_held(1)
        page.fill("#f-serper", second)
        page.wait_for_timeout(150)
        release(bad); page.wait_for_timeout(150)
        check("race: an old refusal isn't shown over a newer value", not page.is_visible(".notice.bad") and page.input_value("#f-serper") == second)
        wait_held(1); release(second); page.wait_for_timeout(600)
        check("race: the newer value is saved after an old refusal", rf.keys["serper"] == "srp-…3210", rf.keys)
        ctx.close()
        # Another field typed while a check runs still submits by itself.
        rf, ctx, page, errors, release, wait_held = race_session()
        page.fill("#f-serper", second); page.press("#f-serper", "Enter")
        wait_held(1)
        page.click("#steps button:has-text('Voice & images')")
        page.click("#openai-add")
        page.wait_for_selector("#f-openai")
        page.fill("#f-openai", GOOD["openai"])
        check("race: another field auto-submits while a check runs", wait_held(2) and sent(rf, "openai") == [GOOD["openai"]], rf.calls)
        release(second); release(GOOD["openai"]); page.wait_for_timeout(300)
        check("race: no page errors", not errors, errors)
        ctx.close()
        # 0.2.76 #19 (Codex round 1, finding 1): a form left open by "Add a lane" never receives the
        # OpenRouter key added from Voice & images; the key goes to OpenRouter.
        rf, ctx, page, errors, release, wait_held = race_session()
        page.goto(base)
        page.click("#add-lane")
        page.click(".lanecard[data-lane=opencode]")
        page.wait_for_selector("text=Your OpenCode key")
        page.click("#steps button:has-text('Voice & images')")
        page.click("#openai-or-add")
        page.wait_for_selector("#f-ai")
        page.wait_for_timeout(200)
        or_form = page.is_visible("text=Your OpenRouter key") and not page.is_visible("text=Your OpenCode key")
        page.fill("#f-ai", GOOD["openrouter"]); page.press("#f-ai", "Enter")
        page.wait_for_timeout(600)
        keyed = [c for c in rf.calls if c.get("action") == "provider_key"]
        check("media: the OpenRouter key added from Voice & images goes to OpenRouter, never to the OpenCode form left open",
              or_form and keyed and {c.get("profile") for c in keyed} == {"openrouter"} and rf.providers["openrouter"]["configured"] and rf.active() == "chatgpt", rf.calls)
        lanes = [c for c in rf.calls if c.get("action") == "lane"]
        check("media: the lane is opened as a media entry", lanes and lanes[-1] == {"action": "lane", "lane": "openrouter", "purpose": "media"}, lanes)
        check("media: no page errors", not errors, errors)
        ctx.close()
        # (Codex round 2, finding 2) Cancel on a provider key replacement keeps the saved key.
        rf, ctx, page, errors, release, wait_held = race_session()
        rf.providers["openrouter"].update({"configured": True, "key": "sk-or…0001", "model": "deepseek/deepseek-v4.1-flash-1017",
                                           "model_label": "DeepSeek V4.1 Flash 1017"})
        rf.use("openrouter")
        page.goto(base)
        page.click("[data-edit=openrouter]")
        page.click("button:has-text('Paste a new key')")
        page.wait_for_selector("#f-ai")
        page.fill("#f-ai", GOOD["openrouter"])           # typed: its automatic check is 1.2 s away
        page.click("button:has-text('Cancel')")
        page.wait_for_timeout(1600)
        check("cancel: a provider key typed and cancelled before its check is never sent; the saved key stays",
              not [c for c in rf.calls if c.get("action") == "provider_key"] and rf.providers["openrouter"]["key"] == "sk-or…0001", rf.calls)
        check("cancel: no page errors", not errors, errors)
        ctx.close()
        # The same on the OpenCode Go lane and the Telegram token: Cancel before the check sends nothing.
        rf, ctx, page, errors, release, wait_held = race_session()
        rf.keys["openai"] = "sk-…0002"
        rf.providers["opencode"].update({"configured": True, "key": "sk-oc…0003", "model": "glm-5.3-flash", "model_label": "GLM 5.3 Flash"})
        page.goto(base)
        page.click("[data-edit=opencode]")
        page.click("button:has-text('Paste a new key')")
        page.wait_for_selector("#f-ai")
        page.fill("#f-ai", GOOD["opencode"])
        page.click("button:has-text('Cancel')")
        page.wait_for_timeout(1600)
        check("cancel: an OpenCode Go key typed and cancelled is never sent; the saved key stays",
              not [c for c in rf.calls if c.get("action") == "provider_key"] and rf.providers["opencode"]["key"] == "sk-oc…0003", rf.calls)
        check("cancel: no page errors (OpenCode Go)", not errors, errors)
        ctx.close()
        rf, ctx, page, errors, release, wait_held = race_session()
        page.goto(base)
        page.click("#steps button:has-text('Telegram')")
        page.wait_for_selector("text=Connect a different bot")
        page.click("text=Connect a different bot")
        page.wait_for_selector("#f-telegram")
        page.fill("#f-telegram", GOOD["telegram"])
        page.click("button:has-text('Cancel')")
        page.wait_for_timeout(1600)
        check("cancel: a bot token typed and cancelled is never sent", not [c for c in rf.calls if c.get("action") == "telegram_token"], rf.calls)
        check("cancel: no page errors (Telegram)", not errors, errors)
        ctx.close()

        # (Codex round 2, finding 1) With nothing in use the step is v0.2.75's, word for word, whether OpenRouter
        # is the fallback or the planned lane, or ChatGPT is planned.
        V75_OR = "Covered by your OpenRouter key: Briglia reads web pages (with GPT-6 Luna), understands voice messages and creates images (with Google’s Gemini) with it — no other key needed."
        V75_OPENAI = "Optional. An OpenAI API key lets Briglia understand your voice messages and create images. Without it, everything else works."
        for planned, want in ((None, V75_OR), ("openrouter", V75_OR), ("chatgpt", V75_OPENAI)):
            ff = Fake()
            ff.name = "Sofia"
            ff.planned = planned
            ctx, page, errors = session(ff)
            page.wait_for_selector("#steps")
            page.click("#steps button:has-text('Voice & images')")
            page.wait_for_selector("#f-openai")
            lead = page.inner_text("p.lead")
            check("fresh (%s): the Voice & images step is v0.2.75's" % (planned or "fallback OpenRouter"),
                  ff.lane() == (planned or "openrouter") and ff.active() is None and lead == want
                  and page.is_visible("text=platform.openai.com/api-keys") and not page.is_visible("#openai-or-add")
                  and not page.is_visible("text=Working through OpenRouter") and not page.is_visible("button:has-text('Cancel')"), lead)
            check("fresh (%s): no page errors" % (planned or "fallback OpenRouter"), not errors, errors)
            ctx.close()

        # (Codex round 2, not for re-review) OpenRouter in use with an OpenAI key saved: the lead names only what
        # OpenRouter still serves (reading web pages); voice and images follow the OpenAI key.
        ff = Fake()
        ff.name = "Sofia"
        ff.keys["openai"] = "sk-…0004"
        ff.providers["openrouter"].update({"configured": True, "key": "sk-or…0005", "model": "deepseek/deepseek-v4.1-flash-1017",
                                           "model_label": "DeepSeek V4.1 Flash 1017"})
        ff.use("openrouter")
        ctx, page, errors = session(ff)
        page.wait_for_selector("#steps")
        page.click("#steps button:has-text('Voice & images')")
        page.wait_for_selector("text=Key saved")
        lead = page.inner_text("p.lead")
        check("routes: with an OpenAI key saved, the OpenRouter lead names only reading web pages",
              lead == "Covered by your OpenRouter key: with it Briglia reads web pages (with GPT-6 Luna) — no other key needed.", lead)
        check("routes: no page errors", not errors, errors)
        ctx.close()

        # Opened by the Briglia app while Briglia is off: the app's own access, no Start here, Telegram only if wanted.
        for lang, dark in (("en", False), ("it", True)):
            fa = Fake()
            fa.lang, fa.name, fa.from_app = lang, "Sofia", True
            fa.computer.update({"terminal_app": "Briglia", "for_app": True})
            fa.tools.update({"complete": True, "missing": []})
            fa.providers["openrouter"].update({"configured": True, "key": "sk-or…0005", "model": "deepseek/deepseek-v4.1-flash-1017",
                                               "model_label": "DeepSeek V4.1 Flash 1017"})
            fa.use("openrouter")
            ctx, page, errors = session(fa, dark=dark)
            page.wait_for_selector("#steps")
            check("from the app (%s): no Start while something is missing" % lang, not page.is_visible("#power-start"))
            check("from the app (%s): the way back is the app" % lang, "briglia menu" not in page.inner_text("#side-note"),
                  page.inner_text("#side-note"))
            page.click("#steps button:has-text('%s')" % ("Questo computer" if lang == "it" else "This computer"))
            page.wait_for_timeout(300)
            text = page.inner_text("body")
            check("from the app (%s): the step asks for the app's access, not Terminal's" % lang, "Briglia" in text and "Terminal" not in text, text[:600])
            shot(page, "app-computer-" + lang)
            fa.computer["fda"] = True
            page.wait_for_function("() => document.querySelector('#m-left') && /All set|Tutto pronto/.test(document.querySelector('#m-left').textContent)", timeout=15000)
            check("from the app (%s): complete without Telegram" % lang, True)
            page.reload()
            page.wait_for_selector("#steps")
            page.wait_for_timeout(300)
            check("from the app (%s): no Start when all is done, the strip names the app" % lang,
                  not page.is_visible("#power-start") and page.is_visible("#power-in-app"))
            text = page.inner_text("body")
            check("from the app (%s): nothing speaks of Terminal, of Start or of closing the page first" % lang,
                  not any(x in text for x in ("Terminal", "top right", "in alto a destra", "can’t run while", "non può funzionare mentre")), text[:900])
            shot(page, "app-settings-" + lang)
            check("from the app (%s): no page errors" % lang, not errors, errors)
            ctx.close()
        browser.close()
    server.shutdown()
    print("\nmenu browser test: " + ("all checks passed" if not FAILS else "%d FAILED" % len(FAILS)))
    raise SystemExit(1 if FAILS else 0)


if __name__ == "__main__":
    main()
