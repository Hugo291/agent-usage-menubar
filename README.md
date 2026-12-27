<p align="center">
  <img src="AppIcon.svg" width="128" alt="Agent Usage">
</p>

# Agent Usage — Claude, Codex and Ollama in your menu bar (macOS)

A tiny native macOS menu-bar widget that shows **what you have left** across
**Claude**, **Codex** and **Ollama Cloud**, at a glance:

- ⌛ your **5-hour** rolling window and 🗓 your **weekly** quota — for each
  (only the windows your plan has: Claude **Ultra**, formerly Max 20x, has no 5-hour limit);
- ⏱ your **pace**: a mark on each bar shows how much *time* is left, and when you are going too
  fast the menu says when the quota will run out ("At this pace: empty Sun 16 around 17:00");
- 💲 today's **combined cost** (via [`ccusage`](https://github.com/ryoppippi/ccusage)) with an **end-of-day projection**;
- 🔔 an optional **notification** the moment a quota window resets.

The menu-bar icons stay monochrome and only turn **orange** (25% left or less) or **red** (10% or less) when a quota gets low.
Click them for the full breakdown.

**▶︎ Live demo & screenshot:** <https://hugo291.github.io/agent-usage-menubar/>

```
  🗓 38%  $436                  ← menu bar (here: Claude, see "Menu bar" below)
┌──────────────────────────────────────┐
│ $437 today        ≈ $768 by midnight │
│ ──────────────────────────────────── │
│ Claude [Ultra]               $436.00 │
│ week  ▬▬▬▬▭│▭▭▭▭▭     38%    3 d 5 h │
│       At this pace: empty Sun 16 …   │
│ ──────────────────────────────────── │
│ Codex [Plus]  3 h ago          $0.75 │
│ 5h    ▬▬▬▬▬▬▬▬▬▬▬    100%            │
│ week  ▬▬▬▬▬▬▬▬│▬▭     78%    5 d 2 h │
│ ──────────────────────────────────── │
│ Refresh  6 min ago                ⌘R │
│ Settings…                         ⌘, │
│ Quit                              ⌘Q │
└──────────────────────────────────────┘
```

## Notification Centre / desktop widget

Besides the menu bar, the app ships two real **WidgetKit widgets**. Add them the usual way —
right-click the desktop → **Edit Widgets**, or click the clock → scroll down → **Edit Widgets**:

| Widget | Shows | Sizes |
|---|---|---|
| **Agent Usage** | the quotas and pace of the providers shown in the menu, today's cost, projection; on the large size, **where Claude's cost goes** | small, medium, large |
| **Agent Usage — Cost detail** | today's cost **split by token type** (cache read / cache write / output / input), with a proportion bar per row | small, medium, large |

A widget does not scroll, so each size shows what fits: when space runs out, the large one drops
the cost bar first, then keeps only the tightest window of each provider. Each widget carries the
time of its figures.

The split is the same one the menu-bar app computes — no prices are hardcoded, a known total is
divided by price *ratios*, so the rows always add up to the cost shown.

It is installed automatically by `install.sh`; nothing extra to do.

**How it gets its numbers.** A widget extension is *always sandboxed*, so it cannot run `ccusage`,
read the keychain, or look inside `~/.codex`. The menu-bar app therefore stays the engine: after
each successful refresh it writes a small JSON snapshot into the **extension's own container** and
asks the system to redraw. A sandbox may always read its own container, which is what lets this
work with a plain ad-hoc signature — an App Group would have required a paid Apple Team ID.

Two consequences worth knowing:

- **The menu-bar app must be running** (it is, at login). If it never ran, the widget says so
  rather than showing zeros.
- **The widget is a mirror, not a live view.** macOS budgets widget reloads; the app pushes a
  refresh whenever it has fresh data, and the widget falls back to a 15-minute timer.

## What the menu bar shows

The dropdown always lists **every** provider it has data for. The bar itself is yours to choose,
from **Settings… → General → Indicator** — handy when one provider runs dry and you want another under your
eyes without clicking:

| Choice | Bar shows |
|---|---|
| **Claude** (default) | `⌛70% 🗓38% $436` — Claude's 5h + weekly, and Claude's cost (weekly alone on Ultra) |
| **Codex** | `⌛100% 🗓78% $0.75` — Codex's windows, and Codex's cost |
| **Ollama** | Ollama's session + weekly when its API reports them, a warning when a limit was just hit, and **no cost** |
| **Today's total cost** | `$437` — the combined spend, nothing else |

The cost always follows the same choice, so the whole bar talks about one thing.

**Today's total cost** shows money only, on purpose: dollars add up across providers, percentages don't
(38% left of Claude's weekly and 78% of Codex's are two unrelated resources — a sum or an average
of them would be a made-up number). The percentages stay one click away in the dropdown.

## Install

One line downloads it, builds it, installs it to `~/Applications`, enables auto-start
at login, and launches it. Nothing to clone, nothing else to set up.

```bash
# macOS 12+, needs the Xcode Command Line Tools:  xcode-select --install
curl -fsSL https://raw.githubusercontent.com/Hugo291/agent-usage-menubar/main/install.sh | bash
```

Prefer to see the code first? Clone it and run the same script:

```bash
git clone https://github.com/Hugo291/agent-usage-menubar.git
cd agent-usage-menubar && ./install.sh
```

Uninstall any time (stops it, disables auto-start, removes the app):

```bash
curl -fsSL https://raw.githubusercontent.com/Hugo291/agent-usage-menubar/main/install.sh | bash -s uninstall
```

> **Optional:** install [`ccusage`](https://github.com/ryoppippi/ccusage)
> (`npm i -g ccusage`) to unlock the daily **$ cost** and **token** figures. The quota
> percentages work without it. Use version **20.0.49 or later** (`npm i -g ccusage@latest`):
> older ones price Claude's 1-hour cache writes at the 5-minute rate, so the Claude total
> comes out too low.

## Where the numbers come from

These are **real server-side numbers**, not a local guess.

### Claude — live, account-wide
The 5-hour / weekly percentages come from `GET https://api.anthropic.com/api/oauth/usage`,
read with the OAuth token Claude Code stores in your **macOS keychain**. On a Max or Ultra plan these
limits are **shared across all Claude surfaces** (Desktop, Code, claude.ai), so the figures
already include your Desktop usage.

**Self-refreshing token (no terminal needed).** The OAuth access token expires every few
hours. The widget **renews it itself** using the refresh token in the keychain, then writes
the updated item back through the Keychain API (never on a command line, where other processes
could read it) — so you never have to keep a terminal open. It only ever touches the
access/refresh token; it never reads your prompts.

**Gentle on the endpoint.** `/usage` rate-limits rapid polling, so the widget refreshes in
the background every ~10 min and, on menu open, only re-fetches when the data is older than
5 minutes — otherwise it shows the cached value. A transient `429` is treated as harmless.

**Plan name.** The keychain says `max` for both Max 5x and Max 20x; the rate-limit tier next to it
tells them apart, and the 20x tier is shown under its current name, **Ultra**. A weekly limit of
its own for one model (Fable, for instance) gets its row once you have started using it.

### Pace
Each window knows its length and its reset time, so the app knows how much *time* is left: that is
the mark on the bar. If consumption goes on at the average rate of the window and runs out before
the reset, the menu and the widgets say when. Nothing is extrapolated during the first 5% of a
window, where a single burst would raise a false alarm.

### Codex — read from local logs (no API)
The widget reads quota snapshots from local Codex logs. It classifies windows by
`window_minutes`, rather than assuming that `primary` always means 5 hours: the
available windows depend on the account and the budget Codex reports.

The reading comes from `~/.codex/sessions/**/rollout-*.jsonl` (`rate_limits` events
for the account's `codex` budget), and, on versions that still log them, the
`X-Codex-*` response headers in `~/.codex/logs_2.sqlite`. The freshest reading wins.
The widget and menu show **remaining** quota (`100 − used_percent`), whereas Codex
may show consumption.

These logs only change when Codex makes a call. The menu-bar app reads them every
minute and when opening the menu, independently of Claude's API and retry backoff.
It shows the age of the reading in both the menu and the desktop widget. Costs
and the other providers also refresh when Claude's API is unavailable; cached
Claude quotas keep their original refresh timestamp. macOS still controls when
a WidgetKit redraw request is displayed.

### Ollama Cloud — opt-in, needs an API key
> **Since October 2026** that endpoint returns request counters only, no quota: the section then
> stays hidden, except right after a cloud model answered `429` (read from Ollama's local logs).
> What follows applies whenever the quotas are reported.

Ollama Cloud publishes its quota at `GET https://ollama.com/api/usage`, and nothing else works:
there is no local trace to read (the desktop app's database only holds conversations), and the
CLI's Ed25519 signature is only good for the model registry. So this section is **off unless you
opt in**:

```bash
# create a key at https://ollama.com/settings/keys, then:
printf '%s' 'YOUR_KEY' > ~/.ollama/widget-key && chmod 600 ~/.ollama/widget-key
```

The widget reads that file at each refresh and never writes the key anywhere. With no file, the
Ollama section simply does not appear — the menu, the widgets and the **Ollama** indicator
all skip it, and nothing else changes.

The account **plan** shown next to the name (`Ollama · pro`) comes from `POST /api/me`.

Two windows are shown, **session** and **weekly** — the API reports each as a consumed fraction
(`usage: 1` means the quota is spent, which is what a `429 … reached your session usage limit`
looks like from the CLI). The account **plan** comes from `POST /api/me`.

**Only server-reported quotas are displayed.** A consumed fraction of 0.706 means
70.6% used and 29.4% remaining; every gauge in this app shows **remaining** quota.
An empty session (`usage: 0`, `models: []`) is labelled inactive rather than shown
as a full gauge. HTTP/format failures clear the gauges and display an unavailable
status instead of silently keeping old values. The menu shows the reading's age.

**Reset dates are not inferred.** The four-week activity period is not a weekly
quota reset, and decreases in usage do not prove a fixed session period. Only an
explicit `resets_at` field from the quota window can produce a countdown; otherwise
the app says that Ollama did not provide the reset time. Old inferred cache dates
are discarded. New credit-based Ollama plans may not correspond to this legacy
session/weekly endpoint; a monthly balance must not be fabricated from it.

Ollama's `activity.cost` covers the **last 4 weeks**, not today, so it is labelled as such and is
never added to the daily total or the projection.

### Local models (Ollama + LM Studio) — automatic counting
Models running on your own Mac have **no quota and no bill**, so there is no percentage
and no dollar figure to show. What there *is* to count is **tokens and requests, per
model** — and that is what this section does.

**The section appears on its own** as soon as either runtime answers on its default port
(Ollama on `11434`, LM Studio on `1234`), listing what is loaded in memory. The token counter starts automatically with the menu-bar app.

**Why a response counter and not a log file.** Neither runtime keeps a usage total you
could read after the fact:

- Ollama's `~/.ollama/logs/server.log` is a Gin **access log** — method, path, status,
  latency, one line per call. No tokens, no model name. Persisting a token total is
  still an [open feature request](https://github.com/ollama/ollama/issues/11118).
- LM Studio prints token counts, but only into `~/.lmstudio/server-logs/` while its
  server is running, in an unversioned text format — and not at all for chats held in
  its own window.

The exact numbers exist in exactly one place: **the responses themselves**, where both
runtimes report their own counts (`prompt_eval_count` / `eval_count` for Ollama,
`usage.prompt_tokens` / `completion_tokens` on the OpenAI-compatible routes both
expose). So the widget reads them there, as they go past.

**Counting is enabled automatically**, with no menu switch. The app listens on the
loopback address only, at **the runtime's port + 1**, and forwards everything to the
real runtime. Point your client at it and its traffic is counted:

| Runtime | Counter address | What to change client-side |
|---|---|---|
| Ollama | `127.0.0.1:11435` | `OLLAMA_HOST=127.0.0.1:11435` |
| LM Studio | `127.0.0.1:1235` | base URL → `http://127.0.0.1:1235/v1` |

Nothing is rewritten in transit — bytes are relayed **verbatim** in both directions and
merely read on the way back, so chunked encoding, SSE streaming and keep-alive keep
working exactly as before. The worst a mistake there can do is miscount; it cannot
corrupt a request. Quitting the menu-bar app closes both counter ports.

Two honest limits: **only traffic that goes through the counter is counted** (anything
sent straight to `11434` / `1234` stays invisible, by construction), and the counters
**reset at local midnight** — this is a "today" figure, like the costs above, not an
archive. If the port is already taken the menu says so rather than counting nothing in
silence.

Local tokens are deliberately kept **out of** the daily cost and the projection.

### Automatic model switches (`~/.ai/llm-bascules.jsonl`)
Other tools that fall back from one LLM to another (quota hit, timeout…) can log each switch
here; the menu then shows **"Model switches"** and today's count, the switches grouped by route
(`from → to`, count, time of the last one) and the reason of the last one underneath.
The file is optional — no file, or no switch today, hides the section. Toggle it in
Settings → Providers → Other menu sections.

One JSON object per line, appended by the writer:

```json
{"ts": "2026-10-08T14:03:12+02:00", "source": "codex-app", "from": "kimi-k3:cloud", "to": "gpt-6-astra", "reason": "429 quota Ollama Cloud"}
```

- `ts` (ISO 8601, fractional seconds and missing offset accepted), `from` and `to` are required;
  `source` (`codex-app`, `skill:use-ollama-cloud`, `llm-call`…) and `reason` are free text.
- Invalid lines (broken JSON, missing/empty field, bad date) are ignored. Only lines of the
  **local day** count: yesterday's disappear at midnight, like the local token counters.
- Read at each existing local refresh (no extra timer); the file is never written by the app.
  Parsing is covered by `tests/test_llm_switches.py`.

### Cost & tokens
`ccusage claude daily` (Claude only — not the agent-wide `ccusage daily`, which would fold in
Codex and others) and `ccusage codex daily` (Codex) provide today's cost and token counts. Each
cost is the **equivalent API price** — `input × in-price + output × out-price + cache-write ×
write-price + cache-read × read-price`, summed per model. It's what the usage *would* cost
pay-as-you-go, **not** what a subscription actually bills.

**Where the money goes.** **Hover either cost** in the menu for a per-token-type split — usually
a reminder that *cache*, not output, drives the number. Prefer it always visible? Turn on **Cost
by token type** in Settings to pin the breakdown as its own rows under each provider. The
split needs no hardcoded prices: it distributes the known total using price *ratios* only, so the
rows always add up to it. Rows under 1% are left to the tooltip.
- **Claude** — output is 5× input on every model, cache write 1.25× (5 minutes) or 2× (1 hour).
  Cache read depends on the model: 0.1× input, 0.05× from Opus/Sonnet 5.5 on, 0.025× from
  Fable 5.1 on. The split is done model by model, on each model's own cost.
- **Codex** — output is 8× input up to gpt-5.3, 6× up to gpt-5.x, 5× from gpt-6 on; cache read is
  0.1×, then 0.05× from gpt-6.1 on. `ccusage` gives one cost per day, not per model, so on a day
  that mixes models with different base prices the split is an estimate; with one model it is exact.

**`codex exec --ephemeral` runs.** `--ephemeral` stops Codex from writing its session file, so
`ccusage` never sees those tokens and they count as $0. The optional `codex-shim` fixes that:
installed ahead of the real `codex` in your `PATH`, it steps aside for every other command, and
for `--ephemeral` runs it records each turn's usage, in Codex's own session format, under
`~/.codex-ephemeral` (a folder Codex doesn't list in its history). The widget adds that folder
to what `ccusage` reads, so those runs are priced like any other.

```bash
install -m 755 codex-shim ~/.local/bin/codex   # ~/.local/bin must come before the real codex in PATH
```

Note the **Claude cost reflects Claude Code (CLI)
usage only** — Claude Desktop chats aren't logged locally, so they aren't counted here (the
**quota %**, being server-side, still covers everything).

## Language

The whole interface is available in **English (default)** and **French**. Switch it from the
**Settings… → General** — the change is instant and remembered.

## Preferences and additional providers

Open **Settings…** from the menu-bar app for a live indicator preview and an always-visible
detailed menu preview beside the settings (no click needed). Choose its indicator, show/hide
provider sections in the menu/widget, and toggle the token cost breakdown.
**Add a provider… → OpenRouter** only needs a name and a standard API key; its
usage URL is preconfigured. It reads `GET https://openrouter.ai/api/v1/key` and
shows daily API spending (`usage_daily`), the remaining **key budget** when
a spending cap exists (`limit_remaining / limit`), and a **daily request gauge**
from `free_model_daily_requests.remaining / limit`. Those numbers are calculated
by OpenRouter server-side, so they include requests made from other machines that
use the same API key. It also reads `GET https://openrouter.ai/api/v1/credits` for the
**account balance** (`total_credits − total_usage`, all keys) and derives the account's
**spend today** from the total seen at the end of the previous local day, so paid usage
made through another key (e.g. one capped at $0 for free models) still shows in dollars.
The first day the app sees the account, it counts from that first reading. No management
key is required.
[OpenRouter endpoint documentation](https://openrouter.ai/docs/api/api-reference/api-keys/get-current-api-key).

**Add a provider… → Alibaba Model Studio** (Qwen / DashScope). A DashScope API key cannot
read quotas, only the Model Studio console can, so the app runs Alibaba's official CLI
(`bl usage summary --days 1 --output json`) every 5 minutes and stores no secret itself.
It shows the **free token quota** of the most-consumed model (`remaining / total`, every
consumed model in the tooltip, with its expiry date) and the **tokens and calls over the
last 24 h** with their **value in dollars**: tokens per model (`bl usage stats`) × the
account console's per-token price (USD on the international site, cached 7 days). The
highest price band is used (peak hours, largest context), hence the `≤`; models still
inside their free quota count as $0 billed (tooltip). It is detected once the CLI is
signed in:

```bash
npm i -g bailian-cli
bl auth login --console --console-site international
```

**Token Plan (subscription).** When the account has one, the same console session also
reads its quota (`zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/usage`, raw response —
`bl usage token-plan` drops the monthly window): **5 h / week / month** used %, with the
reset date. Those windows then replace the free-quota gauge in the bar and the widget;
without a plan the free quota stays. The plan endpoint
(`token-plan.<region>.maas.aliyuncs.com`) needs its own inference key, which the app never
reads — usage only needs the console sign-in below.

Use `--console-site domestic` for a China (Beijing) account. When the console session
expires, the menu shows **Sign-in required** and **Sign in…**. Click it to launch the
international console login in your default browser, finish signing in yourself,
and the app refreshes the quotas automatically. The same button is available in
Settings → Providers and in the menu preview; no terminal command is needed.

For **Custom API**, supply a name, an HTTPS **usage endpoint**, and a key. The app
makes a GET request with `Authorization: Bearer <key>`. Configure at least one
dotted JSON field path: remaining quota **0–100 percent** and/or **daily cost in
USD**, for example `data.remaining_percent` and `data.usage_daily`. A chat endpoint
alone cannot report usage; other authentication schemes/JSON formats need an
adapter. Redirects are refused to avoid forwarding credentials.

Keys are stored in macOS Keychain, never in preferences or widget snapshots.
Keychain access never opens a password dialog. If an OpenRouter key is inaccessible,
the app can read an existing key from `OPENROUTER_API_KEY`, `OPENROUTER_KEY`,
`OR_API_KEY`, or OpenCode's `auth.json`, without saving another copy. This fallback
is restricted to the validated OpenRouter usage endpoint; custom providers do not use it.
Use **Edit…** to replace a key (an empty field keeps the current key), or
**Remove…** to delete the provider and its key. Changing a custom destination
requires re-entering its key. Connection failures are shown explicitly, not as
zero usage. Added providers can also be selected as the menu-bar indicator.
Their costs remain separate from the existing Claude/Codex total to avoid double
counting. Widgets show up to five compact rows; further providers remain in the
menu. Settings and provider definitions persist across restarts.

## Diagnostic modes (CLI)

The built binary lives at `~/Applications/AgentUsage.app/Contents/MacOS/AgentUsage`:

```bash
AgentUsage --once     # real /usage + ccusage call, print and exit
AgentUsage --mock     # no network: fake quotas + real ccusage / Codex data
AgentUsage --refresh  # force an OAuth token refresh + rewrite the keychain item
AgentUsage --notify-test  # send a sample notification
```



## How it's built

A single Swift file compiled with `swiftc` into a self-contained, ad-hoc-signed `.app`
(no Xcode project). It runs as an `LSUIElement` agent (no Dock icon).

| File | Role |
|---|---|
| `AgentUsage.swift` | everything — model, fetch, menu-bar UI, notifications, i18n |
| `install.sh` | build + install + auto-start + launch (and `uninstall`) |
| `Info.plist` | bundle metadata (`LSUIElement`) |
| `AppIcon.icns` | app icon |
| `docs/` | the demo / landing page (GitHub Pages) |

## License

[MIT](LICENSE) © Hugo Ferreira. Free to use, modify and redistribute.

---

*Not affiliated with Anthropic, OpenAI or Ollama. "Claude", "Codex" and "Ollama" are
trademarks of their respective owners. This tool only reads your own usage data.*
