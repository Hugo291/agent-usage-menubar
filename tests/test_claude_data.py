"""Plan name, model limits, pace and cost split: production code on fixed inputs (no account, no network)."""
import pathlib
import subprocess
import tempfile

source = (pathlib.Path(__file__).resolve().parents[1] / 'AgentUsage.swift').read_text()
# Claude Code's keychain item is read-only: writing it locks Claude Code out, renewing without writing signs it out.
assert not any(word in source for word in ('add-generic-password', 'refresh_token"', 'oauth/token'))
source = source[:source.index('// `--once` :')]
source += r'''
func near(_ a: Double?, _ b: Double, _ what: String) { assert(abs((a ?? .nan) - b) < 1e-6, "\(what): \(a ?? .nan) != \(b)") }
UserDefaults.standard.register(defaults: ["widgetLanguage": "en"])

// Plan: the keychain says « max » for both, only the tier tells Ultra from Max.
assert(Auth.planName(["subscriptionType": "max", "rateLimitTier": "default_claude_max_20x"]) == "Ultra")
assert(Auth.planName(["subscriptionType": "max", "rateLimitTier": "default_claude_max_5x"]) == "Max")
assert(Auth.planName(["subscriptionType": "pro"]) == "Pro")
assert(Auth.planName([:]) == nil)

// Token: handed out until its expiry, never after.
func credential(_ left: Double) -> [String: Any] { ["claudeAiOauth": ["accessToken": "t", "expiresAt": (Date().timeIntervalSince1970 + left) * 1000]] }
assert(Auth.validAccessToken(credential(60)) == "t")
assert(Auth.validAccessToken(credential(-1)) == nil)

// Model limits: weekly_scoped only, and only once used.
let scoped = Fetcher.scoped(from: [
    ["kind": "weekly", "percent": 42],
    ["kind": "weekly_scoped", "percent": 0, "scope": ["model": ["display_name": "Fable"]]],
    ["kind": "weekly_scoped", "percent": 12, "percent_precise": 12.5, "scope": ["model": ["display_name": "Opus"]]]] as [[String: Any]])
assert(scoped.count == 1 && scoped[0].name == "Opus" && scoped[0].limit.utilization == 12.5)
assert(Fetcher.scoped(from: nil).isEmpty)

// Pace, on a week half gone.
let now = Date(timeIntervalSince1970: 2_000_000_000), week = QuotaWindow.week
func at(_ used: Double, left: Double) -> Limit { Limit(utilization: used, resetsAt: now.addingTimeInterval(week * left)) }
near(at(60, left: 0.5).timeLeft(length: week, now: now), 50, "time left")
near(at(60, left: 0.5).emptyAt(length: week, now: now)?.timeIntervalSince(now), week * 0.5 * 40 / 60, "empty date")
assert(at(50, left: 0.5).emptyAt(length: week, now: now) == nil, "exactly on pace lasts until the reset")
assert(at(0, left: 0.5).emptyAt(length: week, now: now) == nil)
assert(at(100, left: 0.5).emptyAt(length: week, now: now) == nil, "already empty")
assert(at(30, left: 0.97).emptyAt(length: week, now: now) == nil, "too early to extrapolate")
assert(at(30, left: -0.1).timeLeft(length: week, now: now) == nil)

// A reset in the past empties the window, Claude included.
var stale = Usage()
stale.sevenDay = at(80, left: -0.01)
stale.fiveHour = Limit(utilization: 10, resetsAt: now.addingTimeInterval(60))
assert(stale.freshenClaude(now: now))
assert(stale.sevenDay?.remaining == 100 && stale.sevenDay?.resetsAt == nil && stale.fiveHour?.remaining == 90)
assert(!stale.freshenClaude(now: now), "nothing left to change")
assert(Usage().claudeWindows.isEmpty, "no 5h row for a plan without that limit")

// Projection: silent before 2 am, exact at noon.
let midnight = Calendar.current.startOfDay(for: now)
assert(UI.projectedCost(spentSoFar: 20, now: midnight.addingTimeInterval(1080)) == nil)
near(UI.projectedCost(spentSoFar: 20, now: midnight.addingTimeInterval(43_200)), 40, "projection")

// Price ratios by model.
for (m, r) in [("claude-fable-5-2", 0.025), ("claude-fable-5", 0.1), ("claude-opus-5-6", 0.05), ("claude-opus-5-1", 0.1),
               ("claude-sonnet-5-5-20261001", 0.05), ("claude-opus-4-8", 0.1), ("claude-haiku-5-5", 0.1), ("claude-sonnet-5-20260801", 0.1)] {
    near(PriceRatio.claudeCacheRead(m), r, m)
}
near(PriceRatio.openAI("gpt-5.3-codex").output, 8, "5.3"); near(PriceRatio.openAI("gpt-5.6-sol").output, 6, "5.6")
near(PriceRatio.openAI("gpt-6").cacheRead, 0.1, "6"); near(PriceRatio.openAI("gpt-6.3-astra").cacheRead, 0.05, "6.3")
near(PriceRatio.openAI("codex-auto-review").output, 5, "unnumbered")

// Claude: each model at its own prices ($5 and $1 per M here), the parts add up to ccusage's total.
var d = Ccusage.Data()
Ccusage.addClaude(["daily": [["totalCost": 18.0, "totalTokens": 9e6, "inputTokens": 2e6, "outputTokens": 1e6, "cacheCreationTokens": 2e6, "cacheReadTokens": 4e6,
    "modelBreakdowns": [
        ["modelName": "claude-opus-5-6", "cost": 5 * (1 + 5 + 1.25 + 2 + 0.05 * 2), "inputTokens": 1e6, "outputTokens": 1e6,
         "cacheCreationTokens": 2e6, "cacheCreation1hTokens": 1e6, "cacheReadTokens": 2e6],
        ["modelName": "claude-haiku-5-5", "cost": 1 + 0.1 * 2, "inputTokens": 1e6, "outputTokens": 0, "cacheCreationTokens": 0, "cacheReadTokens": 2e6]]]]], to: &d)
near(d.claudeCosts?.input, 6, "input"); near(d.claudeCosts?.output, 25, "output")
near(d.claudeCosts?.cacheWrite, 16.25, "cache write, 5 min + 1 h"); near(d.claudeCosts?.cacheRead, 0.5 + 0.2, "cache read")

// Codex: same day in both ccusage formats → same split.
let v19: [String: Any] = ["inputTokens": 3e6, "cachedInputTokens": 2e6, "outputTokens": 1e6, "reasoningOutputTokens": 5e5]
let v20: [String: Any] = ["inputTokens": 1e6, "cacheReadTokens": 2e6, "cacheCreationTokens": 0, "outputTokens": 1e6]
for v in [v19, v20] {
    var c = Ccusage.Data()
    let day = v.merging(["costUSD": 8 * 6.1, "totalTokens": 4e6, "models": ["gpt-6.3-astra": v]]) { a, _ in a }
    Ccusage.addCodex(["daily": [day]], to: &c)
    near(c.codexTodayInput, 1e6, "net input"); near(c.codexTodayCacheRead, 2e6, "cached")
    near(c.codexCosts?.input, 8, "codex input"); near(c.codexCosts?.output, 40, "codex output"); near(c.codexCosts?.cacheRead, 0.8, "codex cache")
}
print("PASS: Ultra, model limits, pace, expired windows, projection, price ratios, ccusage 19 and 20")
'''
with tempfile.TemporaryDirectory(prefix='widget-claude-data-test-') as tmp:
    root = pathlib.Path(tmp); path = root / 'main.swift'; path.write_text(source)
    binary = root / 'test'
    subprocess.run(['swiftc', '-module-cache-path', '/tmp/widget-swift-cache', '-swift-version', '5', '-suppress-warnings', str(path), '-o', str(binary),
                    '-framework', 'Cocoa', '-framework', 'Network', '-framework', 'UserNotifications', '-framework', 'WidgetKit'], check=True)
    subprocess.run([str(binary)], check=True, timeout=15)
