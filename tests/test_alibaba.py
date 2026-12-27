"""Alibaba Model Studio: parsing of `bl usage summary --output json`, bl errors, detection (no network, no bl)."""
import pathlib
import subprocess
import tempfile

source = (pathlib.Path(__file__).resolve().parents[1] / 'AgentUsage.swift').read_text()
source = source[:source.index('// `--once` :')]
source += r'''
let p = AddedProvider(name: "Alibaba", url: "", openRouter: false, alibaba: true)
let summary: [String: Any] = [
    "period": ["days": 1],
    "freeTier": [
        ["model": "qwen3.8-max", "remaining": 1_000_000, "total": 1_000_000, "expires": "2027-01-07"],
        ["model": "deepseek-v4.1-flash", "remaining": 800_000, "total": 1_000_000],
        ["model": "qwen3.8-flash", "remaining": 362_917, "total": 1_000_000, "expires": "2027-01-07"],
        ["model": "broken", "remaining": 2_000_000, "total": 1_000_000],
    ],
    "usage": ["modelsCalled": 2, "successfulCalls": 45,
              "usages": [["key": "input_token", "value": 900_000, "unit": "tokens"],
                         ["key": "total_token", "value": 1_200_000, "unit": "tokens"]]],
]
let r = Alibaba.parse(summary, provider: p)
assert(r.error == nil)
assert(r.freeQuotas?.map { $0.model } == ["qwen3.8-flash", "deepseek-v4.1-flash"], "only consumed models, lowest first")
assert(abs((r.remaining ?? 0) - 36.2917) < 0.001 && r.tokens24h == 1_200_000 && r.calls24h == 45)
let untouched = Alibaba.parse(["freeTier": [["model": "qwen3.8-max", "remaining": 5, "total": 5]], "usage": NSNull()], provider: p)
assert(untouched.freeQuotas?.isEmpty == true && untouched.remaining == 100 && untouched.tokens24h == nil)
let none = Alibaba.parse(["freeTier": [] as [Any], "usage": NSNull()], provider: p)
assert(none.error == nil && none.remaining == nil && none.freeQuotas?.isEmpty == true)
assert(Alibaba.parse(["error": "x"], provider: p).error != nil)
// Token Plan : réponse console réelle (enveloppes imbriquées), fractions 0–1, reset en ms.
let planRaw: [String: Any] = ["data": ["DataV2": ["data": ["data": ["per1MonthPercentage": 0.25, "per1MonthResetTime": 1794412800000.0]]]]]
let plan = Alibaba.planWindows(in: planRaw)
assert(plan.count == 1 && plan[0].label == I18n.t("month", "mois") && abs(plan[0].used - 25) < 1e-9)
assert(plan[0].resetsAt == Date(timeIntervalSince1970: 1794412800))
assert(Alibaba.planWindows(in: ["data": ["x": 1]]).isEmpty, "no subscription: no window")
let both = Alibaba.planWindows(in: ["per5HourPercentage": 0.5, "per1WeekPercentage": 2.0])
assert(both.map { $0.used } == [50, 100], "clamped to 100")
assert(Alibaba.message(status: 3, stderr: "") == Alibaba.signInRequired)
assert(!Alibaba.signInRequired.contains("bl auth"))
assert(Alibaba.requiresLogin("Se connecter : " + Alibaba.login), "old readings still render as a short status")
let login = Alibaba.loginProcess("/usr/bin/true")
assert(login.arguments == ["auth", "login", "--console", "--console-site", "international"])
assert(login.environment?["PATH"]?.hasPrefix("/opt/homebrew/bin:/usr/local/bin:") == true)
try! login.run(); login.waitUntilExit()
assert(login.terminationStatus == 0)
let stderr = "{\n  \"warning\": {\"message\": \"fallback\"}\n}\n\n{\n  \"error\": {\"code\": \"API\", \"message\": \"Workspace not found\"}\n}\n"
assert(Alibaba.message(status: 1, stderr: stderr) == "bl (1) : Workspace not found")
assert(Alibaba.message(status: 2, stderr: "boom\nlast line\n") == "bl (2) : last line")
if case .alibaba = AddedProviders.classify("dashscope", name: "DashScope", url: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1") {} else { assert(false) }
let encoded = try! JSONEncoder().encode([AddedProvider(name: "Old", url: "https://example.com/u", openRouter: false)])
let old = String(data: encoded, encoding: .utf8)!.replacingOccurrences(of: ",\"alibaba\":null", with: "")
assert(try! JSONDecoder().decode([AddedProvider].self, from: Data(old.utf8))[0].isAlibaba == false, "configs saved before Alibaba still decode")
let catalog: [String: Any] = ["data": ["DataV2": ["data": ["data": ["list": [["items": [
    ["model": "other", "prices": [["type": "input_token", "price": "9"]]],
    ["model": "deepseek-v4.1-flash", "prices": [
        ["type": "input_token", "timeBand": "offpeak", "price": "0.15"], ["type": "input_token", "timeBand": "peak", "price": "0.3"],
        ["type": "output_token", "timeBand": "peak", "price": "1.2"], ["type": "input_token_cache", "timeBand": "peak", "price": "0.03"]]],
    ["model": "wan2.6-image", "prices": [["type": "image", "price": "0.03"]]],
]]]]]]]]
let ds = Alibaba.prices(in: catalog, model: "deepseek-v4.1-flash")!
assert(ds["input_token"] == 0.3 && ds["output_token"] == 1.2 && ds["input_token_cache"] == 0.03, "peak (highest) band kept")
assert(Alibaba.prices(in: catalog, model: "wan2.6-image") == nil && Alibaba.prices(in: catalog, model: "absent") == nil)
let usage24h: [[String: Any]] = [
    ["model": "deepseek-v4.1-flash", "input_token": 1_000_000, "output_token": 500_000, "input_token_cache": 2_000_000, "total_token": 3_500_000],
    ["model": "qwen-max", "total_token": 1_000_000],
    ["model": "wan2.6-image", "total_token": 5],
]
let tariffs: [String: [String: Double]] = ["deepseek-v4.1-flash": ds, "qwen-max": ["input_token": 1.6, "output_token": 6.4]]
let (value, billed) = Alibaba.cost(usage24h, prices: tariffs, covered: ["deepseek-v4.1-flash"])
assert(abs(value! - (0.3 + 0.6 + 0.06 + 1.6)) < 1e-9, "tokens x $/M, no split counted as input, unpriced model skipped")
assert(abs(billed! - 1.6) < 1e-9, "models still inside their free quota are not billed")
assert(Alibaba.cost(usage24h, prices: [:], covered: []).0 == nil, "no tariff: no amount rather than $0")
print("PASS: Alibaba Token Plan windows, free quota (consumed models, untouched, none), 24 h usage and dollars, bl errors, detection, config compatibility")
'''
with tempfile.TemporaryDirectory(prefix='widget-alibaba-test-') as tmp:
    root = pathlib.Path(tmp)
    swift = root / 'main.swift'
    swift.write_text(source)
    binary = root / 'test'
    subprocess.run(['swiftc', '-module-cache-path', '/tmp/widget-swift-cache', '-swift-version', '5', str(swift), '-o', str(binary), '-framework', 'Cocoa', '-framework', 'Network', '-framework', 'UserNotifications', '-framework', 'WidgetKit'], check=True)
    subprocess.run([str(binary)], check=True, timeout=20)
