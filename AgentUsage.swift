import Cocoa
import Network
import UserNotifications
import WidgetKit
import Security

// Le trousseau « session » utilise encore les API historiques sur macOS.
// Interdit leurs dialogues pour ce processus, y compris après une recompilation.
// Un accès non autorisé échoue ; les permissions du trousseau restent intactes.
SecKeychainSetUserInteractionAllowed(false)

// MARK: - Internationalisation (langue de l'interface)

/// Langue de l'interface. L'anglais est la valeur par défaut (projet open source) ;
/// l'utilisateur peut basculer en français via le menu « Language ». Le choix est
/// persisté dans `UserDefaults`.
enum Lang: String, CaseIterable {
    case en, fr
    var menuTitle: String { self == .fr ? "Français" : "English" }
}

enum I18n {
    private static let key = "widgetLanguage"
    private(set) static var current: Lang = {
        if let s = UserDefaults.standard.string(forKey: key), let l = Lang(rawValue: s) { return l }
        return .en   // anglais par défaut
    }()

    static func set(_ l: Lang) {
        current = l
        UserDefaults.standard.set(l.rawValue, forKey: key)
    }

    /// Renvoie la chaîne anglaise ou française selon la langue courante.
    static func t(_ en: String, _ fr: String) -> String { current == .fr ? fr : en }

    /// Locale pour le formatage des dates/heures.
    static var locale: Locale { Locale(identifier: current == .fr ? "fr_FR" : "en_US") }
}

// MARK: - Fournisseur affiché dans la barre de menus

/// Quel fournisseur la BARRE DE MENUS affiche (le menu déroulant, lui, montre
/// toujours les deux). Pratique quand l'un des deux est à sec : on bascule sur
/// l'autre et on garde son quota sous les yeux sans ouvrir le menu.
enum BarProvider: String, CaseIterable {
    case claude, codex, ollama
    /// Cumul : la barre ne montre que le coût TOTAL du jour (Claude + Codex). Les
    /// pourcentages, eux, ne se cumulent pas (deux ressources distinctes : 70 % de
    /// Claude + 78 % de Codex ne veut rien dire) → ils restent dans le menu déroulant.
    /// `rawValue` historique « both » : ne pas renommer, la préférence est persistée.
    case total = "both"

    var menuTitle: String {
        switch self {
        case .claude: return "Claude"
        case .codex:  return "Codex"
        case .ollama: return "Ollama"
        case .total:  return I18n.t("Today's total cost", "Coût total du jour")
        }
    }
}

enum BarPref {
    private static let key = "widgetBarProvider"
    private(set) static var current: BarProvider = {
        if let s = UserDefaults.standard.string(forKey: key), let p = BarProvider(rawValue: s) { return p }
        return .claude   // Claude par défaut
    }()

    static func set(_ p: BarProvider) {
        current = p
        UserDefaults.standard.set(p.rawValue, forKey: key)
    }
}

/// Option : afficher en permanence la ventilation du coût Claude PAR TYPE de token
/// (cache read / cache write / output / input) directement dans le menu, plutôt que
/// seulement au survol du coût. Persisté dans `UserDefaults` (défaut : masqué).
enum TokenBreakdownPref {
    private static let key = "widgetShowTokenBreakdown"
    private(set) static var enabled: Bool = UserDefaults.standard.bool(forKey: key)

    static func set(_ on: Bool) {
        enabled = on
        UserDefaults.standard.set(on, forKey: key)
    }
}

enum DetailedMenuStyle: String, CaseIterable {
    case normal, compact, ultra, folded
    static var current: DetailedMenuStyle {
        DetailedMenuStyle(rawValue: UserDefaults.standard.string(forKey: "detailedMenuStyle") ?? "compact") ?? .compact
    }
    var title: String {
        switch self {
        case .normal: return I18n.t("Normal (full details)", "Normal (détails complets)")
        case .compact: return I18n.t("Balanced compact", "Compact équilibré")
        case .ultra: return I18n.t("One line each", "Une ligne")
        case .folded: return I18n.t("Expandable compact", "Compact dépliable")
        }
    }
}

enum ContentPref {
    static var hidden: [String] { UserDefaults.standard.stringArray(forKey: "hiddenProviderSections") ?? [] }
    static func visible(_ id: String) -> Bool { !hidden.contains(id) }
    static func setVisible(_ id: String, _ visible: Bool) {
        var list = hidden.filter { $0 != id }
        if !visible { list.append(id) }
        UserDefaults.standard.set(list, forKey: "hiddenProviderSections")
    }
}

// MARK: - Fournisseurs ajoutés dans l'app

/// Les clés ne font jamais partie des préférences, du cache ou du flux du widget.
struct AddedProvider: Codable {
    var id = UUID().uuidString
    var name: String
    var url: String
    var openRouter: Bool
    var remainingPath: String = ""
    var dailyCostPath: String = ""
    var alibaba: Bool? = nil  // Optionnel : les configs enregistrées avant Alibaba se décodent toujours.
    var isAlibaba: Bool { alibaba == true }
    var iconID: String { openRouter ? "openrouter" : isAlibaba ? "alibaba" : id }
}

struct DetectedProvider {
    enum Kind { case builtIn(String), openRouter(hasKey: Bool), alibaba, added, custom }
    var name: String
    var source: String
    var url: String
    var kind: Kind
    var dedupe = ""
}

struct ProviderReading: Codable {
    var id: String
    var name: String
    var remaining: Double?
    var dailyCost: Double?
    var credit: Double?  // Budget restant de LA CLÉ, pas solde global du compte.
    var dailyRequestsRemaining: Double?
    var dailyRequestLimit: Double?
    var error: String?
    var freeQuotas: [FreeQuota]?  // Alibaba : modèles au quota gratuit entamé, le plus bas d'abord.
    var plan: [PlanWindow]?  // Alibaba Token Plan (abonnement) : fenêtres 5 h / semaine / mois.
    var tokens24h: Double?
    var calls24h: Double?
    var cost24h: Double?  // Alibaba : valeur au tarif des tokens des 24 h, quota gratuit compris.
    var balance: Double?  // OpenRouter : solde du COMPTE (toutes clés), en dollars.
    var totalCredits: Double?
}

extension ProviderReading {
    var windows: [QuotaWindow] {
        if let requests = dailyRequestsRemaining, let limit = dailyRequestLimit, limit > 0 {
            return [QuotaWindow(label: I18n.t("day", "jour"), limit: Limit(utilization: 100 - requests / limit * 100, resetsAt: nil))]
        }
        if let plan = plan, freeQuotas != nil {
            return plan.map { QuotaWindow(label: $0.label, limit: Limit(utilization: $0.used, resetsAt: $0.resetsAt)) }
        }
        return remaining.map { [QuotaWindow(label: freeQuotas == nil ? "quota" : I18n.t("free", "gratuit"),
                                            limit: Limit(utilization: 100 - $0, resetsAt: nil))] } ?? []
    }
}

/// Fenêtre de quota d'un abonnement : `used` en % (0–100), remise à zéro à `resetsAt`.
struct PlanWindow: Codable {
    var label: String
    var used: Double
    var resetsAt: Date?
}

struct FreeQuota: Codable {
    var model: String
    var remaining: Double
    var total: Double
    var expires: String?
}

/// Aucun transfert automatique de la clé vers une URL de redirection.
final class ProviderRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum AddedProviders {
    private static let prefsKey = "addedUsageProviders"
    private static let service = "com.hugo.claudeusagewidget.provider-keys"
    static var configs: [AddedProvider] {
        guard let data = UserDefaults.standard.data(forKey: prefsKey) else { return [] }
        return (try? JSONDecoder().decode([AddedProvider].self, from: data)) ?? []
    }
    static var readings: [ProviderReading] = []  // Main thread only.
    static func save(_ configs: [AddedProvider]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(configs), forKey: prefsKey)
    }
    static func key(_ id: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: id,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    @discardableResult static func storeKey(_ key: String?, id: String) -> OSStatus {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: id,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]
        guard let key = key else { return SecItemDelete(q as CFDictionary) }
        let value = [kSecValueData as String: Data(key.utf8)]
        let status = SecItemUpdate(q as CFDictionary, value as CFDictionary)
        if status != errSecItemNotFound { return status }
        return SecItemAdd(q.merging(value) { _, new in new } as CFDictionary, nil)
    }
    /// Lecture ciblée : jamais d'énumération des secrets des autres fournisseurs.
    static func openRouterKey() -> String? {
        var secret: String?
        for name in ["OPENROUTER_API_KEY", "OPENROUTER_KEY", "OR_API_KEY"] {
            if let value = ProcessInfo.processInfo.environment[name], !value.isEmpty { secret = value; break }
        }
        if secret == nil {
            let base = ProcessInfo.processInfo.environment["XDG_DATA_HOME"].map { URL(fileURLWithPath: $0) }
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
            let path = base.appendingPathComponent("opencode/auth.json")
            if let data = try? Data(contentsOf: path),
               let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let entry = root["openrouter"] as? [String: Any], entry["type"] as? String == "api" {
                secret = entry["key"] as? String
            }
        }
        guard let key = secret?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty,
              !key.contains(where: { $0.isWhitespace }) else { return nil }
        return key
    }
    static func importOpenRouter() -> String? {
        guard let key = openRouterKey() else {
            return I18n.t("No OpenRouter API key found in the environment or OpenCode.", "Aucune clé API OpenRouter trouvée dans l'environnement ou OpenCode.")
        }
        var list = configs
        let existing = list.firstIndex { $0.openRouter }
        let provider = existing.map { list[$0] } ?? AddedProvider(name: "OpenRouter", url: "https://openrouter.ai/api/v1/key", openRouter: true)
        let status = storeKey(key, id: provider.id)
        guard status == errSecSuccess else {
            return I18n.t("Keychain import failed (\(status)).", "Échec de l'import dans le Trousseau (\(status)).")
        }
        if existing == nil { list.append(provider) }
        save(list)
        return nil
    }

    /// Fournisseurs configurés dans les outils IA (OpenCode, Codex, environnement).
    /// Ne lit que des noms et des URL ; la seule clé reprise est celle d'OpenRouter, via openRouterKey().
    static func detect() -> [DetectedProvider] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var found: [(id: String, name: String, url: String, source: String)] = []
        let data = (ProcessInfo.processInfo.environment["XDG_DATA_HOME"].map { URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".local/share")).appendingPathComponent("opencode/auth.json")
        if let d = try? Data(contentsOf: data), let root = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
            found += root.keys.sorted().map { ($0, $0, "", "OpenCode") }
        }
        let config = (ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].map { URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".config")).appendingPathComponent("opencode")
        for file in ["opencode.json", "opencode.jsonc"] {
            guard let text = try? String(contentsOf: config.appendingPathComponent(file), encoding: .utf8),
                  let root = jsonc(text) as? [String: Any], let providers = root["provider"] as? [String: Any] else { continue }
            for (id, value) in providers.sorted(by: { $0.key < $1.key }) {
                let entry = value as? [String: Any]
                let url = ((entry?["options"] as? [String: Any])?["baseURL"] as? String) ?? ""
                found.append((id, (entry?["name"] as? String) ?? id, url, "OpenCode"))
            }
        }
        if let toml = try? String(contentsOf: home.appendingPathComponent(".codex/config.toml"), encoding: .utf8) {
            var current: String?
            for line in toml.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                if line.hasPrefix("[") { current = line.hasPrefix("[model_providers.") ? String(line.dropFirst(17).dropLast()) : nil
                    if let id = current { found.append((id, id, "", "Codex")) }
                } else if current != nil, line.hasPrefix("base_url"), let q = line.split(separator: "\"").dropFirst().first {
                    found[found.count - 1].url = String(q)
                }
            }
        }
        if ["OPENROUTER_API_KEY", "OPENROUTER_KEY", "OR_API_KEY"].contains(where: { ProcessInfo.processInfo.environment[$0] != nil }) {
            found.append(("openrouter", "OpenRouter", "", I18n.t("Environment", "Environnement")))
        }
        // Lancée par launchd, l'app ne voit pas toujours l'environnement du shell : la session `bl` compte aussi.
        if ProcessInfo.processInfo.environment["DASHSCOPE_API_KEY"] != nil {
            found.append(("alibaba", "Alibaba Model Studio", "", I18n.t("Environment", "Environnement")))
        }
        if FileManager.default.fileExists(atPath: home.appendingPathComponent(".bailian/config.json").path) {
            found.append(("alibaba", "Alibaba Model Studio", "", "Bailian CLI"))
        }
        var seen = Set<String>(), result: [DetectedProvider] = []
        for f in found {
            let name = f.id.lowercased() == "openrouter" ? "OpenRouter" : f.name
            let item = DetectedProvider(name: name, source: f.source, url: f.url, kind: classify(f.id, name: f.name, url: f.url))
            let key: String
            switch item.kind { case .builtIn(let section): key = "builtin:" + section; case .openRouter: key = "openrouter"; case .alibaba: key = "alibaba"; default: key = f.id.lowercased() }
            if let i = result.firstIndex(where: { $0.dedupe == key }) {
                if !result[i].source.contains(f.source) { result[i].source += " · " + f.source }
                continue
            }
            if seen.insert(key).inserted { var item = item; item.dedupe = key; result.append(item) }
        }
        return result
    }
    static func classify(_ id: String, name: String, url: String) -> DetectedProvider.Kind {
        let text = (id + " " + name + " " + url).lowercased()
        let host = URL(string: url)?.host?.lowercased() ?? ""
        if text.contains("openrouter") { return configs.contains { $0.openRouter } ? .added : .openRouter(hasKey: openRouterKey() != nil) }
        if ["alibaba", "dashscope", "bailian", "modelstudio"].contains(where: text.contains) {
            return configs.contains { $0.isAlibaba } ? .added : .alibaba
        }
        if configs.contains(where: { $0.name.lowercased() == name.lowercased() }) { return .added }
        if ["127.0.0.1", "localhost", "::1"].contains(host) || text.contains("lmstudio") || text.contains("lm studio") {
            return .builtIn(I18n.t("Local models", "Modèles locaux"))
        }
        if text.contains("ollama") { return .builtIn("Ollama") }
        if text.contains("codex") || text.contains("openai") { return .builtIn("Codex") }
        if text.contains("anthropic") || text.contains("claude") { return .builtIn("Claude") }
        return .custom
    }
    /// JSON avec commentaires et virgules finales (format d'OpenCode).
    static func jsonc(_ text: String) -> Any? {
        var out = "", inString = false, escaped = false
        let chars = Array(text); var i = 0
        while i < chars.count {
            let c = chars[i]
            if inString {
                out.append(c)
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
            } else if c == "\"" { inString = true; out.append(c) }
            else if c == "/", i + 1 < chars.count, chars[i + 1] == "/" { while i < chars.count, chars[i] != "\n" { i += 1 }; continue }
            else if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                i += 2; while i + 1 < chars.count, !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }; i += 2; continue
            } else { out.append(c) }
            i += 1
        }
        out = out.replacingOccurrences(of: ",\\s*([}\\]])", with: "$1", options: .regularExpression)
        return try? JSONSerialization.jsonObject(with: Data(out.utf8))
    }

    static func validURL(_ text: String, openRouter: Bool) -> URL? {
        guard let url = URL(string: text), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        if openRouter && (host.lowercased() != "openrouter.ai" || url.path != "/api/v1/key" || (url.port != nil && url.port != 443)) { return nil }
        return url
    }
    /// Chemin JSON simple, p.ex. data.remaining_percent (pas de JSONPath implicite).
    static func number(_ object: Any, path: String) -> Double? {
        guard !path.isEmpty else { return nil }
        var value = object
        for part in path.split(separator: ".", omittingEmptySubsequences: false) {
            guard let dict = value as? [String: Any], let next = dict[String(part)] else { return nil }
            value = next
        }
        if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
        let n = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
        return n.flatMap { $0.isFinite ? $0 : nil }
    }
    static func parse(_ object: Any, provider p: AddedProvider) -> ProviderReading {
        var r = ProviderReading(id: p.id, name: p.name)
        if p.openRouter {
            r.dailyCost = number(object, path: "data.usage_daily")
            r.credit = number(object, path: "data.limit_remaining")
            r.dailyRequestLimit = number(object, path: "data.free_model_daily_requests.limit")
            r.dailyRequestsRemaining = number(object, path: "data.free_model_daily_requests.remaining")
            if let limit = r.dailyRequestLimit, limit > 0, let requests = r.dailyRequestsRemaining,
               !(0...limit).contains(requests) {
                r.error = I18n.t("Invalid daily request quota", "Quota quotidien de requêtes invalide")
            }
            if let cap = number(object, path: "data.limit"), cap > 0, let credit = r.credit {
                r.remaining = max(0, min(100, credit / cap * 100))
            }
        } else {
            r.remaining = number(object, path: p.remainingPath)
            r.dailyCost = number(object, path: p.dailyCostPath)
            if (!p.remainingPath.isEmpty && r.remaining == nil) || (!p.dailyCostPath.isEmpty && r.dailyCost == nil) {
                r.error = I18n.t("JSON field missing or not numeric", "Champ JSON absent ou non numérique")
            }
        }
        if let n = r.dailyRequestsRemaining, n < 0 { r.error = I18n.t("Invalid daily request quota", "Quota quotidien de requêtes invalide") }
        if let n = r.remaining, !(0...100).contains(n) { r.error = I18n.t("Remaining quota must be 0–100", "Quota restant attendu entre 0 et 100") }
        if let n = r.dailyCost, n < 0 { r.error = I18n.t("Invalid daily cost", "Coût du jour invalide") }
        if r.remaining == nil && r.dailyCost == nil && r.credit == nil
            && r.dailyRequestsRemaining == nil && r.error == nil {
            r.error = I18n.t("No supported usage data", "Aucune donnée de consommation reconnue")
        }
        if r.error != nil {
            r.remaining = nil; r.dailyCost = nil; r.credit = nil
            r.dailyRequestsRemaining = nil; r.dailyRequestLimit = nil
        }
        return r
    }
    /// Exécuté en arrière-plan : GET uniquement, sans génération facturable.
    static func read(_ p: AddedProvider) -> ProviderReading {
        if p.isAlibaba { return Alibaba.read(p) }
        var failure = ProviderReading(id: p.id, name: p.name)
        guard let url = validURL(p.url, openRouter: p.openRouter) else {
            failure.error = I18n.t("Invalid HTTPS URL", "URL HTTPS invalide"); return failure
        }
        // Repli limité à l'endpoint OpenRouter validé ci-dessus, sans écrire de secret.
        guard let key = key(p.id) ?? (p.openRouter ? openRouterKey() : nil), !key.isEmpty else {
            failure.error = I18n.t("API key missing or inaccessible", "Clé API absente ou inaccessible"); return failure
        }
        let (object, error) = getJSON(url, key: key)
        guard let obj = object else { failure.error = error; return failure }
        var reading = parse(obj, provider: p)
        // La clé du widget peut être bridée aux modèles gratuits (limite 0 $) pendant que la dépense
        // passe par d'autres clés : /credits, lui, couvre tout le compte.
        if p.openRouter, reading.error == nil, let credits = getJSON(URL(string: "https://openrouter.ai/api/v1/credits")!, key: key).0 {
            applyCredits(credits, to: &reading)
        }
        return reading
    }
    static func applyCredits(_ object: Any, to r: inout ProviderReading, defaults: UserDefaults = .standard, now: Date = Date()) {
        guard let total = number(object, path: "data.total_credits"), let used = number(object, path: "data.total_usage"),
              total >= 0, used >= 0 else { return }
        r.totalCredits = total
        r.balance = total - used
        r.dailyCost = max(r.dailyCost ?? 0, spentToday(used, defaults: defaults, now: now))
    }
    /// OpenRouter ne donne la dépense du jour que PAR CLÉ ; pour le compte entier, on retient le total
    /// dépensé vu en dernier la veille (jour local). Pas vu hier → départ au total actuel.
    // ponytail: la dépense faite avant la 1re lecture d'un jour sans lecture la veille est perdue ; /api/v1/activity exigerait une clé de gestion.
    static func spentToday(_ used: Double, defaults: UserDefaults, now: Date) -> Double {
        let key = "openRouterSpendBaseline", cal = Calendar.current
        let today = cal.startOfDay(for: now).timeIntervalSince1970
        let yesterday = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: now))!.timeIntervalSince1970
        var s = defaults.dictionary(forKey: key) ?? [:]
        if s["day"] as? Double != today {
            let carried = s["day"] as? Double == yesterday ? s["last"] as? Double : nil
            s = ["day": today, "start": min(carried ?? used, used)]
        }
        s["last"] = used
        defaults.set(s, forKey: key)
        return used - (s["start"] as? Double ?? used)
    }
    /// GET authentifié, sans redirection : (JSON, nil) ou (nil, message d'erreur).
    static func getJSON(_ url: URL, key: String) -> (Any?, String?) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 12
        let session = URLSession(configuration: config, delegate: ProviderRedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let semaphore = DispatchSemaphore(value: 0)
        var result: (Any?, String?) = (nil, I18n.t("Request timed out", "Délai dépassé"))
        let task = session.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if error != nil { result.1 = I18n.t("Network error", "Erreur réseau"); return }
            guard let http = response as? HTTPURLResponse else { result.1 = "HTTP"; return }
            guard http.statusCode == 200 else {
                result.1 = http.statusCode == 401 || http.statusCode == 403
                    ? I18n.t("API key refused (HTTP \(http.statusCode))", "Clé API refusée (HTTP \(http.statusCode))") : "HTTP \(http.statusCode)"
                return
            }
            guard let data = data, let obj = try? JSONSerialization.jsonObject(with: data) else {
                result.1 = I18n.t("Invalid JSON response", "Réponse JSON invalide"); return
            }
            result = (obj, nil)
        }
        task.resume()
        guard semaphore.wait(timeout: .now() + 13) == .success else {
            task.cancel(); return (nil, I18n.t("Request timed out", "Délai dépassé"))
        }
        return result
    }
}

// MARK: - Alibaba Model Studio (quota gratuit + consommation)

/// La clé DashScope (`sk-ws-…`) ne sert qu'à l'inférence : le quota n'est exposé que par la
/// console. On passe par le CLI officiel `bl` (npm `bailian-cli`), qui garde sa propre session
/// (`bl auth login --console --console-site international`) — aucun secret lu ici.
enum Alibaba {
    static let login = "bl auth login --console --console-site international"
    static var signInRequired: String { I18n.t("Sign-in required", "Connexion requise") }
    static func requiresLogin(_ error: String) -> Bool {
        // Accepte aussi les anciennes lectures, avant le raccourcissement du message.
        error == "Sign-in required" || error == "Connexion requise" || error.contains(login)
    }
    static func loginProcess(_ bin: String) -> Process {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["auth", "login", "--console", "--console-site", "international"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        env["NO_COLOR"] = "1"
        proc.environment = env
        // Le CLI ouvre le navigateur et conserve le callback local jusqu'à la connexion
        // (15 minutes maximum). Aucun jeton ni URL de callback dans les journaux de l'app.
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        return proc
    }
    static func binary() -> String? {
        ["/opt/homebrew/bin/bl", "/usr/local/bin/bl"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    static func read(_ p: AddedProvider) -> ProviderReading {
        var failure = ProviderReading(id: p.id, name: p.name)
        guard let bin = binary() else {
            failure.error = I18n.t("Install the CLI: npm i -g bailian-cli", "Installer le CLI : npm i -g bailian-cli"); return failure
        }
        let (object, error) = run(bin, ["usage", "summary", "--days", "1"])
        guard let obj = object else { failure.error = error; return failure }
        var r = parse(obj, provider: p)
        if r.error == nil, (r.tokens24h ?? 0) > 0 { addCost(&r, bin: bin) }
        // Sans abonnement, l'API répond sans fenêtre : on reste sur le quota gratuit.
        if r.error == nil, let raw = run(bin, ["console", "call", "--api", planAPI, "--data", "{}"]).0 {
            let windows = planWindows(in: raw)
            if !windows.isEmpty { r.plan = windows; r.remaining = windows.map { max(0, 100 - $0.used) }.min() }
        }
        return r
    }
    /// `bl usage token-plan` ne rend QUE 5 h / semaine ; le forfait mensuel n'existe que dans la réponse brute.
    static let planAPI = "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/usage"
    /// `perXxxPercentage` est une FRACTION (0–1, le CLI la multiplie par 100) ; `perXxxResetTime` en ms.
    static func planWindows(in object: Any) -> [PlanWindow] {
        if let dict = object as? [String: Any] {
            let found = [("per5Hour", "5h"), ("per1Week", I18n.t("week", "hebdo")), ("per1Month", I18n.t("month", "mois"))]
                .compactMap { key, label -> PlanWindow? in
                    guard let used = AddedProviders.number(dict, path: key + "Percentage") else { return nil }
                    let reset = AddedProviders.number(dict, path: key + "ResetTime").map { Date(timeIntervalSince1970: $0 / 1000) }
                    return PlanWindow(label: label, used: min(100, max(0, used * 100)), resetsAt: reset)
                }
            return found.isEmpty ? dict.values.lazy.map { planWindows(in: $0) }.first { !$0.isEmpty } ?? [] : found
        }
        return (object as? [Any])?.lazy.map { planWindows(in: $0) }.first { !$0.isEmpty } ?? []
    }
    /// `bl <args> --output json` : (JSON, nil) ou (nil, message d'erreur).
    static func run(_ bin: String, _ args: [String]) -> (Any?, String?) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = args + ["--output", "json"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")  // `#!/usr/bin/env node`
        env["NO_COLOR"] = "1"
        proc.environment = env
        let out = Pipe(), err = Pipe()
        proc.standardOutput = out; proc.standardError = err
        do { try proc.run() } catch { return (nil, "bl: \(error.localizedDescription)") }
        let kill = DispatchWorkItem { proc.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: kill)
        // Lus en parallèle : un tube plein bloquerait `bl` (et donc l'autre lecture).
        var errData = Data()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { errData = err.fileHandleForReading.readDataToEndOfFile() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        group.wait(); proc.waitUntilExit(); kill.cancel()
        guard proc.terminationStatus == 0 else {
            return (nil, message(status: proc.terminationStatus, stderr: String(decoding: errData, as: UTF8.self)))
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) else {
            return (nil, I18n.t("Invalid JSON response", "Réponse JSON invalide"))
        }
        return (obj, nil)
    }
    /// Dollars des 24 h : tokens par modèle (`usage stats`) × tarif de la console du compte (USD en
    /// international). Échec silencieux : les tokens restent affichés, sans montant.
    static func addCost(_ r: inout ProviderReading, bin: String) {
        // `monitor` sur 48 h glissantes ⊇ la fenêtre de `usage stats --days 1` (hier + aujourd'hui).
        guard let monitor = run(bin, ["monitor", "models", "--days", "2", "--max-results", "50"]).0 as? [String: Any],
              let called = (monitor["list"] as? [[String: Any]])?
                .filter({ (AddedProviders.number($0, path: "callSuccessCount") ?? 0) > 0 })
                .compactMap({ $0["model"] as? String }), !called.isEmpty,
              let stats = run(bin, ["usage", "stats", "--model", called.joined(separator: ","), "--days", "1"]).0 as? [String: Any],
              let items = stats["items"] as? [[String: Any]] else { return }
        var priced: [String: [String: Double]] = [:]
        for model in Set(items.compactMap { $0["model"] as? String }) { priced[model] = prices(model, bin: bin) }
        // Le quota gratuit part en premier (et `bl usage freetier` coupe le modèle à épuisement).
        let covered = Set((r.freeQuotas ?? []).filter { $0.remaining > 0 }.map { $0.model })
        (r.cost24h, r.dailyCost) = cost(items, prices: priced, covered: covered)
    }
    /// (valeur au tarif, part facturée). Modèle sans tarif au token (image, vidéo…) : ignoré.
    static func cost(_ items: [[String: Any]], prices: [String: [String: Double]], covered: Set<String>) -> (Double?, Double?) {
        var value = 0.0, billed = 0.0, any = false
        for item in items {
            guard let model = item["model"] as? String, let p = prices[model], let input = p["input_token"] else { continue }
            let n = { AddedProviders.number(item, path: $0) ?? 0 }
            let split = n("input_token") + n("output_token") + n("input_token_cache")
            let dollars = ((split > 0 ? n("input_token") : n("total_token")) * input   // sans ventilation : tout en entrée
                + n("output_token") * (p["output_token"] ?? input)
                + n("input_token_cache") * (p["input_token_cache"] ?? input)) / 1_000_000
            value += dollars; any = true
            if !covered.contains(model) { billed += dollars }
        }
        return any ? (value, billed) : (nil, nil)
    }
    static let catalogAPI = "zeldaHttp.dashscopeModel./zelda/api/v1/modelCenter/listFoundationModels"
    /// Tarif par type de token ($ / M), mis en cache 7 jours.
    // ponytail: max des tranches (heures pleines, plus gros contexte) → montant majoré, affiché « ≤ ».
    static func prices(_ model: String, bin: String, defaults: UserDefaults = .standard) -> [String: Double]? {
        let key = "alibabaPrices", now = Date().timeIntervalSince1970
        var cache = defaults.dictionary(forKey: key) ?? [:]
        if let hit = cache[model] as? [String: Double], now - (hit["at"] ?? 0) < 7 * 86_400 { return hit }
        let query = ["input": ["pageNo": 1, "pageSize": 50, "group": true, "model": model, "queryPrice": true] as [String: Any]]
        guard let data = try? JSONSerialization.data(withJSONObject: query),
              let obj = run(bin, ["console", "call", "--api", catalogAPI, "--data", String(decoding: data, as: UTF8.self)]).0 else { return nil }
        var found = prices(in: obj, model: model) ?? [:]  // vide aussi en cache : pas de requête à chaque rafraîchissement
        found["at"] = now
        cache[model] = found
        defaults.set(cache, forKey: key)
        return found
    }
    static func prices(in object: Any, model: String) -> [String: Double]? {
        if let dict = object as? [String: Any] {
            if dict["model"] as? String == model, let rows = dict["prices"] as? [[String: Any]] {
                var out: [String: Double] = [:]
                for row in rows {
                    guard let type = row["type"] as? String, let price = AddedProviders.number(row, path: "price") else { continue }
                    out[type] = max(out[type] ?? 0, price)
                }
                return out["input_token"] == nil ? nil : out
            }
            return dict.values.lazy.compactMap { prices(in: $0, model: model) }.first
        }
        return (object as? [Any])?.lazy.compactMap { prices(in: $0, model: model) }.first
    }
    /// Code 3 = AUTH chez `bl` ; sinon le message d'erreur JSON écrit sur stderr, ou sa dernière ligne.
    static func message(status: Int32, stderr: String) -> String {
        if status == 3 { return signInRequired }
        if status == 15 { return I18n.t("bl timed out", "bl : délai dépassé") }  // SIGTERM du minuteur
        let json = stderr.components(separatedBy: "\n\n").compactMap {
            ((try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any])?["error"] as? [String: Any]
        }.last?["message"] as? String
        let line = stderr.split(separator: "\n").last.map(String.init)
        return "bl (\(status)) : " + String((json ?? line ?? "?").prefix(120))
    }
    static func parse(_ object: Any, provider p: AddedProvider) -> ProviderReading {
        var r = ProviderReading(id: p.id, name: p.name)
        guard let root = object as? [String: Any], let rows = root["freeTier"] as? [[String: Any]] else {
            r.error = I18n.t("No supported usage data", "Aucune donnée de consommation reconnue"); return r
        }
        let quotas = rows.compactMap { row -> FreeQuota? in
            guard let model = row["model"] as? String,
                  let left = AddedProviders.number(row, path: "remaining"),
                  let total = AddedProviders.number(row, path: "total"), total > 0, (0...total).contains(left) else { return nil }
            return FreeQuota(model: model, remaining: left, total: total, expires: row["expires"] as? String)
        }
        // Seuls les modèles entamés comptent : les dizaines de quotas intacts ne disent rien.
        r.freeQuotas = Array(quotas.filter { $0.remaining < $0.total }
            .sorted { $0.remaining / $0.total < $1.remaining / $1.total }.prefix(10))
        r.remaining = r.freeQuotas?.first.map { $0.remaining / $0.total * 100 } ?? (quotas.isEmpty ? nil : 100)
        if let usage = root["usage"] as? [String: Any] {
            r.calls24h = AddedProviders.number(usage, path: "successfulCalls")
            r.tokens24h = (usage["usages"] as? [[String: Any]])?
                .first { $0["key"] as? String == "total_token" }.flatMap { AddedProviders.number($0, path: "value") }
        }
        return r
    }
}

// MARK: - Ventilation du coût par type de token

/// Rapports de prix par type de token, relatifs à l'input du même modèle. Aucun prix
/// en dur : seuls ces rapports le sont, vérifiés le 28/12/2026 sur la grille d'Anthropic
/// et la table LiteLLM (celle de `ccusage`). Côté Claude l'output vaut 5× l'input et
/// l'écriture de cache 1,25× (5 min) ou 2× (1 h) sur TOUS les modèles ; seule la lecture varie.
enum PriceRatio {
    static func claudeCacheRead(_ model: String) -> Double {
        guard let r = model.range(of: #"(fable|mythos|opus|sonnet)-5-[0-9](?![0-9])"#, options: .regularExpression),
              let minor = model[r].last?.wholeNumberValue else { return 0.1 }
        if model.contains("opus") || model.contains("sonnet") { return minor >= 5 ? 0.05 : 0.1 }
        return minor >= 1 ? 0.025 : 0.1
    }
    /// La génération se lit dans le nom (« gpt-5.6-sol » → 5.6) ; sans numéro
    /// (« codex-auto-review »), on prend la génération courante.
    static func openAI(_ model: String) -> (cacheRead: Double, output: Double) {
        guard let r = model.range(of: #"[0-9]+(\.[0-9]+)?"#, options: .regularExpression),
              let v = Double(model[r]) else { return (0.05, 5) }
        return (v >= 6.1 ? 0.05 : 0.1, v < 5.4 ? 8 : v < 6 ? 6 : 5)
    }
}

/// Dollars du jour par type de token : un coût TOTAL déjà connu (celui de `ccusage`),
/// réparti au prorata de poids « tokens × rapport de prix ». La somme des postes
/// retombe donc toujours sur le total.
struct TokenCosts: Codable {
    var input = 0.0, output = 0.0, cacheWrite = 0.0, cacheRead = 0.0

    mutating func add(cost: Double, input i: Double, output o: Double, cacheWrite w: Double, cacheRead r: Double) {
        let sum = i + o + w + r
        guard cost > 0, sum > 0 else { return }
        input += cost * i / sum
        output += cost * o / sum
        cacheWrite += cost * w / sum
        cacheRead += cost * r / sum
    }
}

/// Où part l'argent, du poste le plus cher au moins cher. Partagé par le menu
/// (infobulle + lignes) ET par le widget WidgetKit : une seule source de vérité.
enum Breakdown {
    typealias Split = (label: String, dollars: Double, tokens: Double)

    private static func rows(_ c: TokenCosts?, input: Double?, output: Double?,
                             cacheWrite: Double?, cacheRead: Double?) -> [Split]? {
        guard let c = c else { return nil }
        let all: [Split] = [
            (I18n.t("cache read", "cache lu"), c.cacheRead, cacheRead ?? 0),
            (I18n.t("cache write", "cache écrit"), c.cacheWrite, cacheWrite ?? 0),
            (I18n.t("output", "sortie"), c.output, output ?? 0),
            (I18n.t("input", "entrée"), c.input, input ?? 0),
        ]
        let used = all.filter { $0.dollars > 0 }.sorted { $0.dollars > $1.dollars }
        return used.isEmpty ? nil : used
    }

    static func claude(_ u: Usage) -> [Split]? {
        rows(u.claudeCosts, input: u.todayInput, output: u.todayOutput,
             cacheWrite: u.todayCacheWrite, cacheRead: u.todayCacheRead)
    }
    static func codex(_ u: Usage) -> [Split]? {
        rows(u.codexCosts, input: u.codexTodayInput, output: u.codexTodayOutput,
             cacheWrite: u.codexTodayCacheWrite, cacheRead: u.codexTodayCacheRead)
    }
    /// Les postes qui comptent : sous 1 % du total, une ligne n'apprend rien.
    static func main(_ rows: [Split]?) -> [Split] {
        let total = (rows ?? []).reduce(0) { $0 + $1.dollars }
        return (rows ?? []).filter { $0.dollars >= total * 0.01 }
    }
}

// MARK: - Alimentation du widget WidgetKit

/// Le widget du Centre de notifications est une extension EN BAC À SABLE : elle ne
/// peut ni lancer `ccusage`, ni lire le trousseau, ni fouiller `~/.codex`. C'est donc
/// cette app (non sandboxée) qui joue le moteur et lui dépose un instantané dans SON
/// conteneur — un bac à sable peut toujours lire son propre conteneur, ce qui évite
/// un App Group (lequel exigerait un Team ID, donc un compte développeur payant).
enum WidgetFeed {
    static let extensionBundleID = "com.hugo.claudeusagewidget.widget"

    /// `~/Library/Containers/<ext>/Data/Library/Caches/usage-snapshot.json` : côté
    /// extension, c'est exactement ce que renvoie `.cachesDirectory`.
    private static var snapshotURL: URL? {
        let container = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/\(extensionBundleID)/Data")
        // Le conteneur est créé par le système au premier lancement de l'extension.
        // On ne le fabrique PAS à la main : un dossier bricolé sans les métadonnées de
        // containermanagerd risquerait d'empêcher l'extension de démarrer.
        guard FileManager.default.fileExists(atPath: container.path) else { return nil }
        let dir = container.appendingPathComponent("Library/Caches")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("usage-snapshot.json")
    }

    /// Écrit l'instantané puis demande au système de redessiner le widget.
    static func publish(_ u: Usage, updated: Date) {
        // Le rafraîchissement est demandé DANS TOUS LES CAS, même sans conteneur :
        // c'est ce qui pousse le système à instancier l'extension une première fois
        // (et donc à créer le conteneur où l'on pourra écrire au tour suivant).
        defer { WidgetCenter.shared.reloadAllTimelines() }
        guard let url = snapshotURL else { return }   // widget pas encore instancié
        var d: [String: Any] = ["updated": updated.timeIntervalSince1970,
                                "lang": I18n.current.rawValue]
        d["totalCost"] = u.totalTodayCost
        d["projectedCost"] = u.totalTodayCost.flatMap { UI.projectedCost(spentSoFar: $0) }

        // Une liste unique, déjà filtrée et traduite : l'extension n'a qu'à la dessiner.
        var providers: [[String: Any]] = []
        func add(_ id: String, icon: String, _ name: String, plan: String? = nil, cost: Double?, asOf: Date? = nil,
                 windows: [QuotaWindow], error: String? = nil) {
            guard ContentPref.visible(id), !windows.isEmpty || cost != nil || error != nil else { return }
            var p: [String: Any] = ["id": id, "icon": icon, "name": name]
            p["plan"] = plan.map { $0.prefix(1).uppercased() + $0.dropFirst() }
            p["cost"] = cost
            p["asOf"] = asOf?.timeIntervalSince1970
            p["error"] = error
            p["windows"] = windows.map { w -> [String: Any] in
                var o: [String: Any] = ["label": w.label, "remaining": w.limit.remaining]
                o["reset"] = w.limit.resetsAt?.timeIntervalSince1970
                o["length"] = w.length
                o["emptyAt"] = w.emptyAt?.timeIntervalSince1970
                return o
            }
            providers.append(p)
        }
        add("claude", icon: "claude", "Claude", plan: u.claudePlan, cost: u.todayCost, windows: u.claudeWindows)
        add("codex", icon: "codex", "Codex", plan: u.codexPlan, cost: u.codexTodayCost, asOf: u.codexAsOf, windows: u.codexWindows)
        add("ollama", icon: "ollama", "Ollama", plan: u.ollamaPlan, cost: nil, asOf: u.ollamaAsOf, windows: u.ollamaWindows,
            error: u.ollamaAlert ?? u.ollamaError)
        for r in AddedProviders.readings {
            add(r.id, icon: AddedProviders.configs.first { $0.id == r.id }?.iconID ?? r.id, r.name, cost: r.dailyCost,
                windows: r.error == nil ? r.windows : [],
                error: r.error.map { Alibaba.requiresLogin($0) ? Alibaba.signInRequired : $0 })
        }
        d["providers"] = providers
        // Ventilation par type de token : l'extension n'a ni les tarifs ni le mix de modèles.
        func rows(_ b: [Breakdown.Split]?) -> [[String: Any]] {
            Breakdown.main(b).map { ["label": $0.label, "dollars": $0.dollars, "tokens": $0.tokens] }
        }
        if ContentPref.visible("claude") { d["claudeSplit"] = rows(Breakdown.claude(u)) }
        if ContentPref.visible("codex") { d["codexSplit"] = rows(Breakdown.codex(u)) }

        guard let data = try? JSONSerialization.data(withJSONObject: d) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - Modèle

/// Une limite renvoyée par l'API : `utilization` est un pourcentage 0–100 de
/// quota CONSOMMÉ. On expose `remaining` = ce qu'il reste.
struct Limit: Codable {
    var utilization: Double
    var resetsAt: Date?
    var remaining: Double { max(0, min(100, 100 - utilization)) }

    /// Une fenêtre dont l'heure de reset est passée est repartie à zéro côté serveur :
    /// 0 % consommé plutôt qu'un vieux relevé trompeur. Le reset suivant reste inconnu
    /// jusqu'au prochain relevé, d'où `resetsAt: nil`.
    func freshened(now: Date = Date()) -> Limit {
        guard let r = resetsAt, r <= now else { return self }
        return Limit(utilization: 0, resetsAt: nil)
    }

    /// Part du TEMPS qui reste dans une fenêtre de `length` secondes (0–100) : le repère
    /// posé sur la barre. Barre plus courte que le repère = consommation trop rapide.
    func timeLeft(length: TimeInterval, now: Date = Date()) -> Double? {
        guard let left = resetsAt?.timeIntervalSince(now), left > 0, left <= length else { return nil }
        return left / length * 100
    }

    /// Heure à laquelle le quota sera vide si le rythme moyen de la fenêtre continue ;
    /// nil si on tient jusqu'au reset. Pas d'extrapolation avant 5 % de la fenêtre
    /// (8 h sur une semaine) : un pic de début de fenêtre donnerait l'alarme pour rien.
    func emptyAt(length: TimeInterval, now: Date = Date()) -> Date? {
        guard let left = timeLeft(length: length, now: now), left <= 95,
              utilization > 0, remaining > 0, let reset = resetsAt else { return nil }
        let elapsed = length * (1 - left / 100)
        let empty = now.addingTimeInterval(remaining / utilization * elapsed)
        return empty < reset ? empty : nil
    }
}

struct Usage: Codable {
    var fiveHour: Limit?
    var sevenDay: Limit?
    /// Limites hebdomadaires par modèle déjà entamées (vide tant qu'elles sont à 0 %).
    var claudeScoped: [ScopedLimit]?
    /// Nom du forfait Claude (« Ultra », « Max », « Pro »…), pour l'en-tête de section.
    var claudePlan: String?
    /// Coût API équivalent Claude dépensé aujourd'hui (ccusage). Sur abonnement c'est
    /// une « valeur consommée », pas une dépense réelle facturée.
    var todayCost: Double?
    /// Tokens Claude consommés aujourd'hui (ccusage).
    var todayTokens: Double?
    /// Ventilation Claude par type de token (infobulle au survol du coût).
    var todayInput: Double?
    var todayOutput: Double?
    var todayCacheWrite: Double?
    var todayCacheRead: Double?
    var claudeCosts: TokenCosts?
    /// Codex (OpenAI), via `ccusage codex` — coût + tokens du jour.
    var codexTodayCost: Double?
    var codexTodayTokens: Double?
    /// Ventilation Codex par type de token. `codexTodayInput` est l'input NON caché.
    var codexTodayInput: Double?
    var codexTodayCacheRead: Double?
    var codexTodayOutput: Double?
    var codexTodayCacheWrite: Double?
    var codexCosts: TokenCosts?
    /// Quotas Codex (fenêtre 5 h + hebdo) lus dans les sessions du CLI Codex.
    var codexFiveHour: Limit?
    var codexSevenDay: Limit?
    var codexPlan: String?
    /// Horodatage du dernier relevé Codex (pour afficher son âge / sa péremption).
    var codexAsOf: Date?

    /// Quotas Ollama Cloud (fenêtres « session » et « weekly »), lus sur
    /// `ollama.com/api/usage`. Pas d'heure de reset : l'API n'en publie aucune.
    var ollamaSession: Limit?
    var ollamaWeekly: Limit?
    var ollamaPlan: String?
    var ollamaAsOf: Date?
    var ollamaError: String?
    var ollamaSessionInactive: Bool?
    /// Dernier 429 d'un modèle cloud Ollama, lu dans les journaux du serveur local.
    var ollamaLimitHit: Date?
    var ollamaLimitModel: String?
    /// Alerte « limite atteinte » tant que le 429 a moins de 5 h (fenêtre session).
    var ollamaAlert: String? {
        guard let d = ollamaLimitHit, Date().timeIntervalSince(d) < 5 * 3600 else { return nil }
        return "⛔ " + I18n.t("Limit reached", "Limite atteinte")
            + (ollamaLimitModel.map { " · \($0)" } ?? "") + " · " + UI.agoText(d)
    }
    /// Coût Ollama sur les 4 DERNIÈRES SEMAINES (c'est la période que l'API renvoie,
    /// pas la journée) → à afficher tel quel, JAMAIS à additionner au total du jour.
    var ollamaCost4w: Double?

    /// Modèles LOCAUX (Ollama local, LM Studio) : consommation du JOUR, comptée par
    /// le compteur intégré (cf. `LocalCounter`). Détail par runtime puis par modèle.
    /// Aucun coût ici — ces modèles tournent sur ta machine, ils ne facturent rien —
    /// donc rien de tout ça n'entre dans `totalTodayCost`.
    var localByRuntime: [String: [String: LocalModelUse]]?
    /// Runtimes qui répondent à l'instant du relevé (indépendant du comptage).
    var localDetected: [String]?
    /// Modèles résidents en mémoire au moment du relevé, par runtime.
    var localLoaded: [String: [String]]?
    /// Échéance de déchargement (epoch) des modèles résidents, par runtime puis modèle.
    var localExpiry: [String: [String: Double]]?
    /// Occupation GPU globale (%) au relevé.
    var localGPU: Double?
    /// Processus hors Ollama / LM Studio qui ont des poids de modèle chargés sur le GPU.
    var localProcs: [LocalProc]?
    /// Bascules automatiques de modèle LLM du jour (`~/.ai/llm-bascules.jsonl`), plus anciennes d'abord.
    var llmSwitches: [LlmSwitch]?

    var localTokens: Double? {
        guard let by = localByRuntime else { return nil }
        let t = by.values.reduce(0.0) { acc, byModel in
            acc + byModel.values.reduce(0.0) { $0 + $1.total }
        }
        return t > 0 ? t : nil
    }
    var localRequests: Int? {
        guard let by = localByRuntime else { return nil }
        let n = by.values.reduce(0) { acc, byModel in
            acc + byModel.values.reduce(0) { $0 + $1.requests }
        }
        return n > 0 ? n : nil
    }

    /// Coût total du jour, toutes sources confondues (Claude + Codex). Les modèles
    /// locaux en sont ABSENTS : ils ne coûtent rien, les y compter pour 0 $ n'ajoute
    /// rien, et leur inventer un prix d'API serait une mesure imaginaire.
    var totalTodayCost: Double? {
        let parts = [todayCost, codexTodayCost].compactMap { $0 }
        return parts.isEmpty ? nil : parts.reduce(0, +)
    }

    var claudeWindows: [QuotaWindow] {
        [QuotaWindow.short(fiveHour), .weekly(sevenDay)].compactMap { $0 }
            + (claudeScoped ?? []).compactMap { .weekly($0.limit, label: $0.name) }
    }
    var codexWindows: [QuotaWindow] {
        [QuotaWindow.short(codexFiveHour), .weekly(codexSevenDay)].compactMap { $0 }
    }
    var ollamaWindows: [QuotaWindow] {
        [ollamaSession.map { QuotaWindow(label: "session", limit: $0, symbol: "bolt") },
         ollamaWeekly.map { QuotaWindow(label: I18n.t("week", "hebdo"), limit: $0) }].compactMap { $0 }
    }

    mutating func apply(_ c: Ccusage.Data) {
        todayCost = c.todayCost; todayTokens = c.todayTokens
        todayInput = c.todayInput; todayOutput = c.todayOutput
        todayCacheWrite = c.todayCacheWrite; todayCacheRead = c.todayCacheRead
        claudeCosts = c.claudeCosts
        codexTodayCost = c.codexTodayCost; codexTodayTokens = c.codexTodayTokens
        codexTodayInput = c.codexTodayInput; codexTodayOutput = c.codexTodayOutput
        codexTodayCacheWrite = c.codexTodayCacheWrite; codexTodayCacheRead = c.codexTodayCacheRead
        codexCosts = c.codexCosts
    }

    /// Quotas Claude dont l'heure de reset est passée → repartis à zéro. Codex le fait
    /// à la lecture de ses journaux ; Claude vient du réseau, donc parfois du cache.
    /// Renvoie vrai si quelque chose a changé.
    mutating func freshenClaude(now: Date = Date()) -> Bool {
        func expired(_ l: Limit?) -> Bool { l?.resetsAt.map { $0 <= now } ?? false }
        guard expired(fiveHour) || expired(sevenDay) || (claudeScoped ?? []).contains(where: { expired($0.limit) }) else { return false }
        fiveHour = fiveHour?.freshened(now: now)
        sevenDay = sevenDay?.freshened(now: now)
        claudeScoped = claudeScoped?.filter { !expired($0.limit) }
        return true
    }
}

/// Une fenêtre de quota prête à afficher : même source pour la barre, le menu,
/// le widget et le mode texte.
struct QuotaWindow {
    let label: String
    let limit: Limit
    var length: TimeInterval? = nil     // nil : durée inconnue, donc pas de rythme
    var symbol = "calendar"
    var emptyAt: Date? { length.flatMap { limit.emptyAt(length: $0) } }
    var timeLeft: Double? { length.flatMap { limit.timeLeft(length: $0) } }

    static let fiveHours: TimeInterval = 5 * 3600
    static let week: TimeInterval = 7 * 86_400
    static func short(_ l: Limit?) -> QuotaWindow? {
        l.map { QuotaWindow(label: I18n.t("5h", "5 h"), limit: $0, length: fiveHours, symbol: "hourglass") }
    }
    static func weekly(_ l: Limit?, label: String? = nil) -> QuotaWindow? {
        l.map { QuotaWindow(label: label ?? I18n.t("week", "hebdo"), limit: $0, length: week) }
    }
}

/// Limite hebdomadaire propre à un modèle (« Fable »…), en plus de la limite générale.
struct ScopedLimit: Codable {
    var name: String
    var limit: Limit
}

enum FetchResult {
    case ok(Usage)
    case partial(Usage, String) // Claude indisponible, autres fournisseurs actualisés
}

// MARK: - Cache disque

struct CachedUsage: Codable {
    var savedAt: Date
    var usage: Usage
}

/// Persiste la dernière réponse pour un affichage instantané au lancement et pour
/// continuer à montrer des chiffres pendant une indisponibilité (429, hors-ligne).
enum Cache {
    static var url: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.hugo.claudeusagewidget", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("usage.json")
    }

    static func save(_ usage: Usage, at date: Date) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(CachedUsage(savedAt: date, usage: usage)) {
            try? data.write(to: url)
        }
    }

    static func load() -> CachedUsage? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard var cached = try? dec.decode(CachedUsage.self, from: data) else { return nil }
        // Migration : les anciennes versions avaient inventé des resets Ollama.
        cached.usage.ollamaSession?.resetsAt = nil
        cached.usage.ollamaWeekly?.resetsAt = nil
        if cached.usage.ollamaAsOf == nil && (cached.usage.ollamaSession != nil || cached.usage.ollamaWeekly != nil) {
            cached.usage.ollamaSession = nil; cached.usage.ollamaWeekly = nil
            cached.usage.ollamaError = I18n.t("Awaiting a verified reading", "En attente d'un relevé vérifié")
        }
        _ = cached.usage.freshenClaude()
        return cached
    }
}

// MARK: - Notifications système

/// Bannière macOS via le framework moderne **UserNotifications**
/// (`UNUserNotificationCenter`). `configure()` (au lancement) pose le délégué et
/// demande l'autorisation une fois ; `send` délivre une bannière immédiate.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    private let center = UNUserNotificationCenter.current()

    /// À appeler une fois au démarrage : délégué + demande d'autorisation. NB :
    /// l'autorisation n'est accordée que si l'app est lancée **via LaunchServices**
    /// (`open` / item de connexion / Finder), pas en exécutant le binaire à la main.
    func configure() {
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { granted, err in
            Fetcher.dbg("notif auth granted=\(granted) err=\(String(describing: err))")
        }
    }

    func send(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        // trigger nil → délivrance immédiate ; identifiant unique → pas de coalescing.
        center.add(UNNotificationRequest(identifier: UUID().uuidString,
                                         content: content, trigger: nil)) { err in
            if let err = err { Fetcher.dbg("notif add error: \(err.localizedDescription)") }
        }
    }

    /// Présente la bannière même si l'app est considérée au premier plan.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler:
                                    @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}

// MARK: - Détection des reset de quota

/// Surveille la **réinitialisation** de chaque fenêtre de quota (Claude 5 h / hebdo,
/// Codex 5 h / hebdo) et envoie une notification système à chaque reset.
///
/// Signal = l'heure de reset (`resets_at`) d'une fenêtre. Un reset est détecté soit
/// quand cette heure connue est **dépassée** (`now ≥ borne`), soit quand une donnée
/// fraîche porte une heure de reset **postérieure** (la fenêtre a roulé pendant qu'on
/// ne regardait pas — app endormie, etc.). On mémorise sur disque, par fenêtre, la
/// dernière borne vue (`lastBoundary`) et la dernière borne déjà notifiée
/// (`firedBoundary`) → exactement UNE notif par reset réel. Au lancement on adopte
/// l'état courant comme référence (`notify: false`) pour ne pas signaler un reset
/// survenu pendant que l'app était fermée.
enum ResetWatcher {
    struct State: Codable { var lastBoundary: Date?; var firedBoundary: Date? }

    private static var url: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.hugo.claudeusagewidget", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("resets.json")
    }

    private static func loadAll() -> [String: State] {
        guard let d = try? Data(contentsOf: url) else { return [:] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([String: State].self, from: d)) ?? [:]
    }

    private static func saveAll(_ s: [String: State]) {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(s) { try? d.write(to: url) }
    }

    /// Les fenêtres surveillées : (clé stable, libellé pour la notif, limite associée).
    private static func windows(_ u: Usage) -> [(key: String, label: String, limit: Limit?)] {
        let win5h = I18n.t("5h window", "fenêtre 5 h")
        let winWk = I18n.t("weekly quota", "quota hebdo")
        return [
            ("claude5h", "Claude · \(win5h)", u.fiveHour),
            ("claude7d", "Claude · \(winWk)", u.sevenDay),
            ("codex5h",  "Codex · \(win5h)",  u.codexFiveHour),
            ("codex7d",  "Codex · \(winWk)",  u.codexSevenDay),
        ]
    }

    private static func notify(_ label: String, next: Date?) {
        var body = I18n.t("Quota full again.", "Quota de nouveau plein.")
        if let n = next { body += " " + I18n.t("Next", "Prochain") + " " + UI.resetText(n) }
        Notifier.shared.send(title: "✅ " + label + " " + I18n.t("reset", "réinitialisé"), body: body)
    }

    /// `notify == false` : met à jour l'état SANS rien notifier (adoption de référence
    /// au lancement). `tol` absorbe une éventuelle gigue de quelques secondes sur la
    /// borne (les vrais reset sautent d'heures).
    static func process(_ u: Usage, now: Date = Date(), notify shouldNotify: Bool = true) {
        let tol: TimeInterval = 60
        var states = loadAll()
        for (key, label, limit) in windows(u) {
            var st = states[key] ?? State()
            if let r = limit?.resetsAt {
                if let last = st.lastBoundary {
                    if r > last.addingTimeInterval(tol) {
                        // La fenêtre a roulé : la borne précédente s'est réinitialisée.
                        if shouldNotify && st.firedBoundary != last { notify(label, next: r) }
                        st.firedBoundary = last
                        st.lastBoundary = r
                    } else {
                        st.lastBoundary = max(last, r)   // même fenêtre rafraîchie
                    }
                } else {
                    // Première observation : on prend la borne comme référence ; si elle
                    // est déjà passée, on la marque traitée (pas de notif rétroactive).
                    st.lastBoundary = r
                    if r <= now { st.firedBoundary = r }
                }
            }
            // L'heure de reset connue est atteinte → la fenêtre est repartie à zéro.
            if let last = st.lastBoundary, now >= last, st.firedBoundary != last {
                if shouldNotify { notify(label, next: nil) }
                st.firedBoundary = last
            }
            states[key] = st
        }
        saveAll(states)
    }
}

// MARK: - Authentification OAuth (lecture + rafraîchissement autonome du token)

/// Gère le jeton OAuth de Claude Code stocké dans le trousseau (item
/// « Claude Code-credentials »). Le widget sait **rafraîchir lui-même** le jeton
/// via le `refresh_token` quand il expire, puis le réécrit dans le trousseau.
/// → plus besoin de lancer Claude Code dans le terminal pour le renouveler.
/// Tout le reste de l'item (autres clés) est préservé tel quel à la réécriture.
enum Auth {
    /// client_id public de Claude Code (même valeur que le CLI).
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let tokenURL = URL(string: "https://console.anthropic.com/v1/oauth/token")!
    static let service = "Claude Code-credentials"

    /// Lit TOUT le credential JSON (on conserve les autres clés à la réécriture).
    static func readCredential() -> [String: Any]? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", service, "-w"]
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Réécrit le credential dans le trousseau (même item, en place). Par l'API, pas par
    /// `security … -w <json>` : un argument de commande est lisible par `ps`. Écrire est
    /// permis à toute app (droit « encrypt » de l'item) ; relire, non : la lecture passe
    /// donc toujours par `security`, seul à en avoir le droit avec Claude Code.
    @discardableResult
    static func writeCredential(_ obj: [String: Any]) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: NSUserName(),
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]
        return SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess
    }

    /// Access token encore valide (marge de 2 min), sinon nil.
    static func validAccessToken(_ cred: [String: Any]) -> String? {
        guard let o = cred["claudeAiOauth"] as? [String: Any],
              let tok = o["accessToken"] as? String, !tok.isEmpty else { return nil }
        if let exp = (o["expiresAt"] as? NSNumber)?.doubleValue {
            let nowMs = Date().timeIntervalSince1970 * 1000
            if nowMs >= exp - 120_000 { return nil }   // expiré ou sur le point de l'être
        }
        return tok
    }

    /// Rafraîchit via le refresh_token, réécrit le trousseau, renvoie le nouvel
    /// access token (ou nil en cas d'échec : réseau, refresh_token invalide…).
    static func refresh(_ cred: [String: Any]) -> String? {
        guard var o = cred["claudeAiOauth"] as? [String: Any],
              let rt = o["refreshToken"] as? String, !rt.isEmpty else { return nil }
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("claude-usage-widget/1.0", forHTTPHeaderField: "User-Agent")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "refresh_token": rt,
            "client_id": clientID,
        ])
        req.timeoutInterval = 15

        var result: [String: Any]?
        var status = -1
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse { status = http.statusCode }
            if let data = data { result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
            sem.signal()
        }.resume()
        sem.wait()

        Fetcher.dbg("refresh → HTTP \(status)")
        guard status == 200, let r = result,
              let newAccess = r["access_token"] as? String, !newAccess.isEmpty else { return nil }
        o["accessToken"] = newAccess
        if let newRefresh = r["refresh_token"] as? String, !newRefresh.isEmpty {
            o["refreshToken"] = newRefresh   // rotation : on persiste le nouveau pour rester en phase
        }
        if let expiresIn = (r["expires_in"] as? NSNumber)?.doubleValue {
            o["expiresAt"] = (Date().timeIntervalSince1970 + expiresIn) * 1000
        }
        var full = cred
        full["claudeAiOauth"] = o
        let ok = writeCredential(full)
        Fetcher.dbg("réécriture trousseau: \(ok ? "ok" : "échec")")
        return newAccess
    }

    /// Token prêt à l'emploi : valide depuis le trousseau, sinon rafraîchi.
    /// nil seulement si aucun credential présent ou refresh impossible.
    static func ensureToken() -> String? {
        guard let cred = readCredential() else { return nil }
        if let tok = validAccessToken(cred) { return tok }
        Fetcher.dbg("token expiré → refresh…")
        return refresh(cred)
    }

    /// Nom COMMERCIAL du forfait. Depuis le 30/10/2026, « Max 20x » s'appelle « Ultra » et
    /// « Max 5x » simplement « Max ». Le trousseau garde « max » dans les deux cas : seul
    /// `rateLimitTier` les distingue.
    static func planName(_ oauth: [String: Any]) -> String? {
        guard let type = oauth["subscriptionType"] as? String, !type.isEmpty else { return nil }
        if type == "max", (oauth["rateLimitTier"] as? String)?.contains("max_20x") == true { return "Ultra" }
        return type.capitalized
    }
    static func plan() -> String? {
        (readCredential()?["claudeAiOauth"] as? [String: Any]).flatMap(planName)
    }
}

// MARK: - Récupération des données

enum Fetcher {
    static let debug = ProcessInfo.processInfo.environment["CUW_DEBUG"] != nil
    static func dbg(_ s: String) {
        if debug { FileHandle.standardError.write(("[dbg] " + s + "\n").data(using: .utf8)!) }
    }

    static func parseDate(_ s: String?) -> Date? {
        guard let s = s else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        // Replonge sans les microsecondes si le format à fractions échoue.
        f.formatOptions = [.withInternetDateTime]
        let stripped = s.replacingOccurrences(
            of: #"\.\d+"#, with: "", options: .regularExpression)
        return f.date(from: stripped)
    }

    static func limit(from any: Any?) -> Limit? {
        guard let d = any as? [String: Any] else { return nil }
        // utilization peut arriver en Int ou Double selon le JSON.
        let util: Double
        if let v = d["utilization"] as? Double { util = v }
        else if let v = d["utilization"] as? Int { util = Double(v) }
        else { return nil }
        return Limit(utilization: util, resetsAt: parseDate(d["resets_at"] as? String))
    }

    /// Limites hebdo par modèle, dans `limits[]` (elles remplacent `seven_day_opus` et
    /// `seven_day_sonnet`, toujours nuls depuis). À 0 %, elles n'apprennent rien : omises.
    static func scoped(from any: Any?) -> [ScopedLimit] {
        ((any as? [[String: Any]]) ?? []).compactMap { l in
            guard l["kind"] as? String == "weekly_scoped",
                  let used = ((l["percent_precise"] as? NSNumber) ?? (l["percent"] as? NSNumber))?.doubleValue, used > 0,
                  let model = (l["scope"] as? [String: Any])?["model"] as? [String: Any],
                  let name = model["display_name"] as? String else { return nil }
            return ScopedLimit(name: name, limit: Limit(utilization: used, resetsAt: parseDate(l["resets_at"] as? String)))
        }
    }

    /// Appel SYNCHRONE de l'endpoint /usage (on tourne déjà sur une file de fond).
    /// Renvoie (code HTTP, JSON, message d'erreur réseau éventuel).
    private static func callUsage(_ token: String) -> (Int, [String: Any]?, String?) {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("claude-usage-widget/1.0", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 15
        var code = -1; var json: [String: Any]?; var errMsg: String?
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err = err { errMsg = err.localizedDescription }
            if let http = resp as? HTTPURLResponse { code = http.statusCode }
            if let data = data { json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
            sem.signal()
        }.resume()
        sem.wait()
        return (code, json, errMsg)
    }

    /// Remplit la partie « modèles locaux » d'un `Usage`. Sortie en fonction séparée
    /// parce qu'elle sert aussi aux modes diagnostic (`--mock`, `--local`), qui ne
    /// passent pas par `fetch`.
    static func readLocal(into u: inout Usage) {
        let probe = LocalRuntimes.probe()
        if !probe.detected.isEmpty {
            u.localDetected = probe.detected.map { $0.rawValue }
            var loaded: [String: [String]] = [:]
            for (rt, names) in probe.loaded where !names.isEmpty { loaded[rt.rawValue] = names }
            u.localLoaded = loaded.isEmpty ? nil : loaded
            var exp: [String: [String: Double]] = [:]
            for (rt, byModel) in probe.expiry where !byModel.isEmpty { exp[rt.rawValue] = byModel }
            u.localExpiry = exp.isEmpty ? nil : exp
        }
        u.localGPU = GPUProbe.utilization()
        let procs = GPUProbe.processes()
        u.localProcs = procs.isEmpty ? nil : procs
        let sw = LlmSwitches.today()
        u.llmSwitches = sw.isEmpty ? nil : sw
        let day = LocalUsage.today()
        // Un runtime peut avoir servi ce matin puis s'être arrêté : on garde ses
        // compteurs même s'il ne répond plus à la sonde.
        if !day.runtimes.isEmpty { u.localByRuntime = day.runtimes }
        dbg("local détectés=\(probe.detected.map { $0.rawValue }) tokens=\(String(describing: u.localTokens)) requêtes=\(String(describing: u.localRequests))")
    }

    static func fetch(previous: Usage? = nil, _ completion: @escaping (FetchResult) -> Void) {
        DispatchQueue.global().async {
            func done(_ r: FetchResult) { DispatchQueue.main.async { completion(r) } }

            var u = previous ?? Usage()
            dbg("lecture ccusage (Claude + Codex)…")
            let c = Ccusage.read()
            u.apply(c)
            dbg("ccusage coût=\(String(describing: c.todayCost)) tokens=\(String(describing: c.todayTokens)) codex=\(String(describing: c.codexTodayCost))")

            // Quotas Codex (5 h + hebdo), lus dans les sessions du CLI Codex.
            let cl = CodexLimits.read()
            u.codexFiveHour = cl.fiveHour
            u.codexSevenDay = cl.sevenDay
            u.codexPlan = cl.plan
            u.codexAsOf = cl.asOf
            dbg("codex quotas 5h=\(String(describing: cl.fiveHour?.remaining)) hebdo=\(String(describing: cl.sevenDay?.remaining)) plan=\(String(describing: cl.plan))")

            // Quotas Ollama Cloud (optionnels : seulement si une clé est configurée).
            u.ollamaSession = nil; u.ollamaWeekly = nil; u.ollamaCost4w = nil
            u.ollamaError = nil; u.ollamaAsOf = nil; u.ollamaSessionInactive = nil
            if let ol = OllamaLimits.read() {
                u.ollamaSession = ol.session
                u.ollamaWeekly = ol.weekly
                u.ollamaCost4w = ol.cost4w
                u.ollamaPlan = ol.plan
                u.ollamaError = ol.error
                u.ollamaSessionInactive = ol.sessionInactive
                if ol.error == nil { u.ollamaAsOf = Date() }
                dbg("ollama session=\(String(describing: ol.session?.remaining)) hebdo=\(String(describing: ol.weekly?.remaining))")
            }

            // Modèles locaux : détection (toujours) + compteurs du jour (s'il y en a).
            readLocal(into: &u)

            dbg("préparation du token (lecture trousseau / refresh si expiré)…")
            guard let token = Auth.ensureToken() else {
                dbg("aucun token exploitable (ni valide, ni rafraîchissable)")
                done(.partial(u, I18n.t("Claude session expired. Sign back in to Claude.", "Session Claude expirée. Reconnecte-toi à Claude."))); return
            }

            u.claudePlan = Auth.plan() ?? u.claudePlan
            dbg("token prêt, requête /usage…")
            var (code, obj, errMsg) = callUsage(token)

            // Token rejeté malgré tout : on force un refresh puis on réessaie une fois.
            if code == 401 || code == 403 {
                dbg("401/403 → refresh forcé + nouvel essai")
                if let cred = Auth.readCredential(), let t2 = Auth.refresh(cred) {
                    (code, obj, errMsg) = callUsage(t2)
                }
            }

            dbg("réponse /usage (code=\(code), err=\(String(describing: errMsg)))")
            if let e = errMsg, code < 0 { done(.partial(u, e)); return }          // vrai échec réseau
            if code == 401 || code == 403 { done(.partial(u, I18n.t("Claude session expired. Sign back in to Claude.", "Session Claude expirée. Reconnecte-toi à Claude."))); return }
            guard code == 200, let obj = obj else { done(.partial(u, "HTTP \(code)")); return }

            u.fiveHour = limit(from: obj["five_hour"])
            u.sevenDay = limit(from: obj["seven_day"])
            u.claudeScoped = scoped(from: obj["limits"])
            done(.ok(u))
        }
    }
}

// MARK: - Quotas Ollama Cloud

/// Ollama Cloud publie ses quotas sur `GET https://ollama.com/api/usage`. Contrairement
/// à Codex il n'y a AUCUNE trace locale à lire (la base de l'app ne contient que des
/// conversations), et contrairement à Claude on ne peut pas réutiliser une session
/// existante : la signature Ed25519 du CLI ne vaut que pour le registre. Il faut donc
/// une clé API, que l'utilisateur crée lui-même sur ollama.com/settings/keys et dépose
/// dans `~/.ollama/widget-key`. Sans ce fichier, la section n'est simplement pas affichée.
///
/// Forme de la réponse (vérifiée le 31/08/2026) :
///   {"activity":{"cost":"0.00000","period":{"type":"last_4_weeks",…}},
///    "limits":{"session":{"usage":1,…},"weekly":{"usage":0.094,…}}}
/// `usage` est une FRACTION CONSOMMÉE (0–1), pas un pourcentage : 1 = quota épuisé.
/// Les `bytes` derniers octets d'un fichier, en texte (la première ligne peut être
/// tronquée, y compris au milieu d'un caractère UTF-8).
func tailText(_ path: String, bytes: UInt64 = 1_000_000) -> String? {
    guard let h = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? h.close() }
    let size = (try? h.seekToEnd()) ?? 0
    try? h.seek(toOffset: size > bytes ? size - bytes : 0)
    return (try? h.readToEnd()).map { String(decoding: $0, as: UTF8.self) }
}

enum OllamaLimits {
    struct Reading {
        var session: Limit?
        var weekly: Limit?
        var cost4w: Double?
        var plan: String?
        var error: String?
        var sessionInactive = false
    }

    static var keyPath: String { NSHomeDirectory() + "/.ollama/widget-key" }

    /// Clé lue à chaque appel (et jamais journalisée) : ainsi une clé révoquée puis
    /// remplacée est prise en compte sans redémarrer le widget.
    private static func apiKey() -> String? {
        guard let raw = try? String(contentsOfFile: keyPath, encoding: .utf8) else { return nil }
        let k = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return k.isEmpty ? nil : k
    }

    /// Plan du compte (`/api/me` → "pro", "free"…). Récupéré une seule fois : il ne
    /// bouge pas d'un rafraîchissement à l'autre.
    private static var cachedPlan: String?
    private static func plan(_ key: String) -> String? {
        if let p = cachedPlan { return p }
        guard let url = URL(string: "https://ollama.com/api/me") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = Data("{}".utf8)
        req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 10
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, _, _ in
            defer { sem.signal() }
            guard let data = data,
                  let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return }
            // La clé est capitalisée côté Ollama ("Plan"), pas "plan".
            cachedPlan = (o["Plan"] as? String)?.lowercased()
        }.resume()
        _ = sem.wait(timeout: .now() + 12)
        return cachedPlan
    }

    /// N'infère jamais les resets depuis la période d'activité (qui couvre 4 semaines).
    static func parse(_ root: [String: Any]) -> Reading {
        var r = Reading()
        guard let limits = root["limits"] as? [String: Any] else {
            // Depuis début octobre 2026, `/api/usage` ne renvoie plus que des compteurs
            // de requêtes, sans aucun quota : rien à afficher, Ollama cloud est masqué.
            if root["totals"] != nil { return r }
            r.error = I18n.t("Usage format not supported", "Format de consommation non pris en charge")
            return r
        }
        func window(_ name: String) -> Limit? {
            guard let w = limits[name] as? [String: Any],
                  let used = AddedProviders.number(w, path: "usage"), (0...1).contains(used) else { return nil }
            // L'API fournit une fraction CONSOMMÉE. Les jauges montrent le RESTANT.
            return Limit(utilization: used * 100,
                         resetsAt: Fetcher.parseDate(w["resets_at"] as? String))
        }
        r.session = window("session")
        r.weekly = window("weekly")
        if let session = limits["session"] as? [String: Any],
           let models = session["models"] as? [[String: Any]], models.isEmpty,
           r.session?.utilization == 0 {
            r.sessionInactive = true
            r.session = nil  // Pas de jauge « pleine » pour une session non démarrée.
        }
        if r.session == nil && r.weekly == nil && !r.sessionInactive {
            r.error = I18n.t("Quota data unavailable", "Quotas indisponibles")
        }
        if let activity = root["activity"] as? [String: Any],
           let period = activity["period"] as? [String: Any],
           period["type"] as? String == "last_4_weeks",
           let cost = AddedProviders.number(activity, path: "cost"), cost >= 0 {
            r.cost4w = cost
        }
        return r
    }

    /// Dernier 429 d'un modèle CLOUD dans les journaux du serveur Ollama local (un
    /// modèle local ne renvoie jamais 429) : seul signal « limite atteinte » depuis
    /// qu'Ollama ne publie plus ses quotas.
    /// - `codex-proxy.log` : `… route=ollama model="x" … status=429` (avec le modèle) ;
    /// - `server.log` : lignes GIN 429 hors `/v1/responses` et `/api/codex/`, qui sont
    ///   le trafic du proxy Codex (route ChatGPT comprise), déjà couvert ci-dessus.
    // ponytail: un client tiers qui appelle /v1/responses en direct sur un modèle cloud
    // n'est pas vu ; à couvrir si ça arrive.
    static func lastRateLimit(logs: String = NSHomeDirectory() + "/.ollama/logs") -> (date: Date, model: String?)? {
        var best: (date: Date, model: String?)?
        func keep(_ d: Date?, _ m: String?) {
            if let d = d, d > (best?.date ?? .distantPast) { best = (d, m) }
        }
        let iso = ISO8601DateFormatter()
        for line in tailText(logs + "/codex-proxy.log")?.split(separator: "\n") ?? []
        where line.contains("route=ollama") && line.contains("status=429") {
            let model = line.range(of: "model=\"[^\"]*", options: .regularExpression)
                .map { String(line[$0].dropFirst(7)) }
            keep(line.split(separator: " ").first.flatMap { iso.date(from: String($0)) }, model)
        }
        let gin = DateFormatter()
        gin.locale = Locale(identifier: "en_US_POSIX")
        gin.dateFormat = "yyyy/MM/dd - HH:mm:ss"
        for line in tailText(logs + "/server.log")?.split(separator: "\n") ?? []
        where line.hasPrefix("[GIN]") && line.contains("| 429 |")
            && !line.contains("\"/v1/responses\"") && !line.contains("/api/codex/") {
            keep(gin.date(from: String(line.dropFirst(6).prefix(21))), nil)
        }
        return best
    }

    static func read() -> Reading? {
        guard let key = apiKey(),
              let url = URL(string: "https://ollama.com/api/usage") else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 12

        var out: Reading?
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let data = data,
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else {
                let message = code == 401 || code == 403
                    ? I18n.t("API key refused", "Clé API refusée")
                    : I18n.t("Usage unavailable (HTTP \(code))", "Consommation indisponible (HTTP \(code))")
                out = Reading(error: message)
                Fetcher.dbg("ollama /api/usage → HTTP \(code)")
                return
            }
            out = parse(root)
        }.resume()
        if sem.wait(timeout: .now() + 15) != .success {
            return Reading(error: I18n.t("Usage request timed out", "Délai de lecture de consommation dépassé"))
        }
        if let o = out, o.session != nil || o.weekly != nil || o.error != nil || o.sessionInactive {
            out?.plan = plan(key)
        }
        return out
    }
}

// MARK: - Modèles LOCAUX (Ollama local + LM Studio)

/// Les deux runtimes locaux gérés. Ils tournent sur TA machine : ni quota, ni
/// facture. Ce qu'on compte ici, ce sont donc des **tokens** et des **requêtes**,
/// jamais des dollars (cf. `LocalCounter` pour le « pourquoi » de la méthode).
enum LocalRuntime: String, Codable, CaseIterable {
    case ollama, lmstudio

    var displayName: String { self == .ollama ? "Ollama" : "LM Studio" }

    /// Port d'écoute du runtime lui-même (sa valeur par défaut).
    var upstreamPort: UInt16 { self == .ollama ? 11434 : 1234 }

    /// Port d'écoute du compteur. Convention : port du runtime **+ 1**, pour que
    /// l'adresse à mettre côté client reste facile à retenir.
    var counterPort: UInt16 { upstreamPort + 1 }

    /// Sonde de présence — elle sert AUSSI à lister les modèles chargés, donc un
    /// seul appel suffit par rafraîchissement.
    var probePath: String { self == .ollama ? "/api/ps" : "/api/v0/models" }

    var upstreamBase: String { "http://127.0.0.1:\(upstreamPort)" }
    var counterBase: String { "http://127.0.0.1:\(counterPort)" }

    /// Ce que l'utilisateur doit régler côté client pour passer par le compteur.
    var clientHint: String {
        self == .ollama ? "OLLAMA_HOST=127.0.0.1:\(counterPort)"
                        : "base URL → \(counterBase)/v1"
    }
}

/// Un modèle qui tourne hors Ollama / LM Studio (script MLX, llama.cpp, Draw Things…).
struct LocalProc: Codable, Equatable {
    var pid: Int32
    var model: String
    var engine: String
    var program: String
    var started: Double
}

/// Qui occupe le GPU. macOS n'attribue pas le temps GPU des calculs MLX au processus
/// (`AppUsage` reste vide), on part donc de l'autre bout : les processus qui ont
/// ouvert le GPU (AGXDeviceUserClient) ET gardent des poids de modèle ouverts.
enum GPUProbe {
    private static func run(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private static func matches(_ pattern: String, _ text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    static func utilization() -> Double? {
        let out = run("/usr/sbin/ioreg", ["-r", "-d", "1", "-c", "IOAccelerator"])
        return matches(#""Device Utilization %"=(\d+)"#, out).first.flatMap(Double.init)
    }

    /// `etime` de ps : [[jj-]hh:]mm:ss → secondes.
    private static func seconds(_ etime: String) -> Double {
        let dayParts = etime.split(separator: "-")
        let days = dayParts.count == 2 ? Double(dayParts[0]) ?? 0 : 0
        let hms = (dayParts.last ?? "").split(separator: ":").compactMap { Double($0) }
        return days * 86_400 + hms.reduce(0) { $0 * 60 + $1 }
    }

    static func modelName(_ paths: [String]) -> String {
        for p in paths {
            if let hub = matches(#"models--([^/]+)"#, p).first {
                return hub.replacingOccurrences(of: "--", with: "/")
            }
        }
        let first = paths.sorted()[0]
        if first.hasSuffix(".gguf") {
            return URL(fileURLWithPath: first).deletingPathExtension().lastPathComponent
        }
        // Dossiers-composants (diffusers, mflux) → on remonte jusqu'au dossier du modèle.
        let generic: Set<String> = ["transformer", "text_encoder", "text_encoder_2", "vae", "unet",
                                    "tokenizer", "tokenizer_2", "scheduler", "snapshots", "blobs"]
        var dir = URL(fileURLWithPath: first).deletingLastPathComponent()
        while generic.contains(dir.lastPathComponent) || dir.lastPathComponent.count == 40 {
            dir.deleteLastPathComponent()
        }
        return dir.lastPathComponent
    }

    static func processes() -> [LocalProc] {
        let io = run("/usr/sbin/ioreg", ["-r", "-c", "AGXDeviceUserClient", "-w0", "-d1"])
        let own = getpid()
        let pids = Set(matches(#""IOUserClientCreator" = "pid (\d+),"#, io).compactMap { Int32($0) })
            .filter { $0 != own }
        guard !pids.isEmpty else { return [] }
        let list = pids.map(String.init).joined(separator: ",")

        var weights: [Int32: [String]] = [:]
        var cur: Int32?
        for line in run("/usr/sbin/lsof", ["-nP", "-w", "-F", "pn", "-p", list]).split(separator: "\n") {
            if line.hasPrefix("p") { cur = Int32(line.dropFirst()); continue }
            guard let pid = cur, line.hasPrefix("n") else { continue }
            let path = String(line.dropFirst())
            if path.hasSuffix(".safetensors") || path.hasSuffix(".gguf") || path.hasSuffix(".mlpackage") {
                weights[pid, default: []].append(path)
            }
        }
        guard !weights.isEmpty else { return [] }

        let now = Date().timeIntervalSince1970
        var out: [LocalProc] = []
        let ps = run("/bin/ps", ["-o", "pid=,etime=,args=", "-p",
                                 weights.keys.map(String.init).joined(separator: ",")])
        for line in ps.split(separator: "\n") {
            let f = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard f.count == 3, let pid = Int32(f[0]), let paths = weights[pid] else { continue }
            let args = String(f[2])
            // Déjà affichés dans leur propre bloc, avec leur TTL.
            if args.contains("Ollama.app") || args.contains("LM Studio") || args.contains(".lmstudio") { continue }
            let a = args.lowercased()
            let engine = a.contains("mlx") || a.contains("mflux") ? "MLX"
                : a.contains("llama") ? "llama.cpp"
                : a.contains("draw things") ? "Draw Things"
                : a.contains("torch") ? "PyTorch" : "Metal"
            let words = args.split(separator: " ").map(String.init)
            let script = words.first { $0.hasSuffix(".py") }
            let program = URL(fileURLWithPath: script ?? words[0]).lastPathComponent
            out.append(LocalProc(pid: pid, model: modelName(paths), engine: engine,
                                 program: program, started: now - seconds(String(f[1]))))
        }
        return out.sorted { $0.started < $1.started }
    }
}

/// Consommation d'UN modèle sur la journée.
struct LocalModelUse: Codable {
    var requests: Int = 0
    var input: Double = 0
    var output: Double = 0
    var total: Double { input + output }
}

/// Une bascule automatique de modèle LLM (une ligne de `~/.ai/llm-bascules.jsonl`),
/// écrite par d'autres outils : `{"ts": ISO 8601, "source", "from", "to", "reason"}`.
struct LlmSwitch: Codable, Equatable {
    var ts: Date
    var source: String
    var from: String
    var to: String
    var reason: String
}

enum LlmSwitches {
    static var path: String { NSHomeDirectory() + "/.ai/llm-bascules.jsonl" }

    static func parseDate(_ s: String) -> Date? {
        let a = ISO8601DateFormatter()
        if let d = a.date(from: s) { return d }
        a.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = a.date(from: s) { return d }
        let f = DateFormatter()                       // sans fuseau → heure locale
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.date(from: s)
    }

    /// Bascules du JOUR LOCAL de `now`, triées par date. Fichier absent ou ligne
    /// invalide (JSON cassé, `ts`/`from`/`to` manquant ou vide) → ignoré, sans erreur.
    static func today(path: String = path, now: Date = Date()) -> [LlmSwitch] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        var out: [LlmSwitch] = []
        for line in text.split(whereSeparator: \.isNewline) {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let ts = (obj["ts"] as? String).flatMap(parseDate),
                  let from = obj["from"] as? String, !from.isEmpty,
                  let to = obj["to"] as? String, !to.isEmpty,
                  Calendar.current.isDate(ts, inSameDayAs: now) else { continue }
            out.append(LlmSwitch(ts: ts, source: obj["source"] as? String ?? "",
                                 from: from, to: to, reason: obj["reason"] as? String ?? ""))
        }
        return out.sorted { $0.ts < $1.ts }
    }

    /// Regroupe par trajet « from → to » : nombre, dernière bascule ; la plus récente d'abord.
    static func grouped(_ list: [LlmSwitch]) -> [(route: String, count: Int, last: LlmSwitch)] {
        var by: [String: (Int, LlmSwitch)] = [:]
        for s in list {
            let k = "\(s.from) → \(s.to)"
            by[k] = ((by[k]?.0 ?? 0) + 1, s)          // `list` est trié : la dernière écrase
        }
        return by.map { (route: $0.key, count: $0.value.0, last: $0.value.1) }
            .sorted { $0.last.ts > $1.last.ts }
    }
}

/// Le compteur du jour, par runtime puis par modèle. `day` est une date LOCALE
/// (`yyyyMMdd`) : au premier accès d'un jour nouveau, tout repart de zéro.
struct LocalUsageDay: Codable {
    var day: String = ""
    var runtimes: [String: [String: LocalModelUse]] = [:]

    var totalTokens: Double {
        runtimes.values.reduce(0.0) { acc, byModel in
            acc + byModel.values.reduce(0.0) { $0 + $1.total }
        }
    }
    var totalRequests: Int {
        runtimes.values.reduce(0) { acc, byModel in
            acc + byModel.values.reduce(0) { $0 + $1.requests }
        }
    }
}

/// Persistance des compteurs locaux. Écrit depuis les files du relais (une par
/// connexion), lu depuis la file de rafraîchissement → tout passe par une file
/// série dédiée.
enum LocalUsage {
    private static let q = DispatchQueue(label: "com.hugo.claudeusagewidget.localusage")

    private static var url: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.hugo.claudeusagewidget", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("local-usage.json")
    }

    private static func dayKey(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd"
        return f.string(from: date)
    }

    private static func loadRaw() -> LocalUsageDay {
        guard let d = try? Data(contentsOf: url) else { return LocalUsageDay() }
        return (try? JSONDecoder().decode(LocalUsageDay.self, from: d)) ?? LocalUsageDay()
    }

    /// Enregistre UNE requête terminée. Asynchrone : le relais ne doit jamais
    /// attendre le disque pendant qu'il recopie des octets.
    static func record(runtime: LocalRuntime, model: String, input: Double, output: Double) {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        q.async {
            var st = loadRaw()
            let key = dayKey()
            if st.day != key { st = LocalUsageDay(day: key, runtimes: [:]) }  // bascule de jour
            var byModel = st.runtimes[runtime.rawValue] ?? [:]
            var use = byModel[name] ?? LocalModelUse()
            use.requests += 1
            use.input += max(0, input)
            use.output += max(0, output)
            byModel[name] = use
            st.runtimes[runtime.rawValue] = byModel
            try? JSONEncoder().encode(st).write(to: url, options: .atomic)
        }
    }

    /// Les compteurs du jour. Un fichier daté d'hier renvoie un jour VIDE plutôt
    /// que des chiffres périmés.
    static func today() -> LocalUsageDay {
        q.sync {
            let st = loadRaw()
            return st.day == dayKey() ? st : LocalUsageDay(day: dayKey(), runtimes: [:])
        }
    }
}

/// Lit, au fil de l'eau, les compteurs de tokens qui passent dans les RÉPONSES d'un
/// runtime local. On ne s'appuie sur aucune trace laissée par Ollama ou LM Studio :
/// vérifié, ni l'un ni l'autre ne conserve de total d'usage (le log d'Ollama est un
/// journal d'accès Gin — requêtes et latences, pas de tokens ; côté LM Studio les
/// chiffres n'existent que dans les logs du serveur, quand il tourne). La seule
/// source exacte et commune aux deux, c'est donc le corps des réponses — que chacun
/// remplit lui-même.
///
/// La recherche est volontairement TEXTUELLE et sans structure : on repère les clés
/// telles qu'elles défilent, dans l'ordre, ce qui marche aussi bien sur du NDJSON
/// (Ollama), du SSE (`/v1/chat/completions`) que sur une réponse d'un seul bloc.
/// Les clés sont ancrées sur leur guillemet ouvrant, ce qui évite de confondre
/// `"eval_count"` avec `"prompt_eval_count"`, ou `"prompt_tokens"` avec le
/// `"prompt_tokens_count"` des statistiques LM Studio (sans quoi on compterait
/// deux fois la même requête).
final class LocalSniffer {
    private let runtime: LocalRuntime
    private var pending = ""          // fenêtre glissante de texte pas encore analysé
    private var model: String?        // dernier modèle annoncé sur CETTE connexion
    private var carriedInput: Double? // input vu, en attente de son output

    /// Assez pour contenir une clé coupée en deux par une frontière de paquet
    /// (`"prompt_eval_count":1234567` ≈ 27 octets, un nom de modèle ≈ 80).
    private static let window = 256

    /// Le délimiteur final (`,` `}` `]`) n'est PAS décoratif : sans lui, un nombre
    /// coupé par une frontière de paquet (`…"eval_count":2` | `98,…`) serait lu comme
    /// « 2 » et le reste jeté. En l'exigeant, un nombre incomplet ne matche pas — il
    /// reste dans le tampon et sera lu entier au paquet suivant. En JSON, un nombre
    /// est toujours suivi de l'un des trois.
    private static let scanner: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            #"(?<!\\)"(model)"\s*:\s*"([^"]{1,160})""# + "|" +
            #"(?<!\\)"(?:prompt_eval_count|prompt_tokens|input_tokens)"\s*:\s*([0-9]{1,12})\s*[,}\]]"# + "|" +
            #"(?<!\\)"(?:eval_count|completion_tokens|output_tokens)"\s*:\s*([0-9]{1,12})\s*[,}\]]"#)

    init(runtime: LocalRuntime) { self.runtime = runtime }

    /// Octets reçus DU runtime. Ils sont relayés tels quels par ailleurs : ici on ne
    /// fait que lire, donc un décodage approximatif (un caractère multi-octets coupé
    /// en bout de paquet) est sans conséquence.
    func consume(_ data: Data) {
        guard let rx = LocalSniffer.scanner else { return }
        pending += String(decoding: data, as: UTF8.self)
        let ns = pending as NSString
        var lastEnd = 0
        for m in rx.matches(in: pending, options: [],
                            range: NSRange(location: 0, length: ns.length)) {
            lastEnd = m.range.location + m.range.length
            if m.range(at: 1).location != NSNotFound {
                model = ns.substring(with: m.range(at: 2))
            } else if m.range(at: 3).location != NSNotFound {
                // Deux entrées d'affilée = la requête précédente n'avait pas de sortie
                // (un embedding, typiquement) : on la clôt avant d'ouvrir la suivante.
                if carriedInput != nil { commit(output: 0) }
                carriedInput = Double(ns.substring(with: m.range(at: 3)))
            } else if m.range(at: 4).location != NSNotFound {
                commit(output: Double(ns.substring(with: m.range(at: 4))) ?? 0)
            }
        }
        // On ne garde que la queue : jamais les octets déjà analysés (sinon la même
        // requête serait comptée deux fois), jamais plus que la fenêtre (sinon le
        // tampon enfle sans fin sur une réponse longue).
        let keep = max(lastEnd, ns.length - LocalSniffer.window)
        if keep >= ns.length {
            pending = ""
        } else if keep > 0 {
            // On recale sur une frontière de caractère : un `keep` calculé en unités
            // UTF-16 peut tomber au milieu d'une paire de substitution.
            pending = ns.substring(from: ns.rangeOfComposedCharacterSequence(at: keep).location)
        }
    }

    /// Fin de connexion : une requête sans jeton de sortie (embedding) est close ici.
    func finish() { if carriedInput != nil { commit(output: 0) } }

    /// On clôt une requête sur son compteur de SORTIE, parce que les deux runtimes
    /// écrivent l'entrée avant la sortie (`prompt_eval_count` puis `eval_count` chez
    /// Ollama, `prompt_tokens` puis `completion_tokens` dans l'objet `usage`). Si un
    /// jour l'ordre s'inversait, le pire serait une requête comptée deux fois — les
    /// totaux de tokens, eux, resteraient justes.

    private func commit(output: Double) {
        let input = carriedInput ?? 0
        carriedInput = nil
        guard output > 0 || input > 0 else { return }
        LocalUsage.record(runtime: runtime, model: model ?? "—", input: input, output: output)
    }
}

/// Relais TCP pour UNE connexion cliente. Les octets sont recopiés **à l'identique**
/// dans les deux sens ; on se contente de les LIRE au passage côté réponse. Comme
/// rien n'est réécrit, le cadrage HTTP (chunked, SSE, keep-alive) reste forcément
/// intact : au pire on compte mal, jamais on ne casse un échange.
final class LocalRelay {
    private let client: NWConnection
    private let server: NWConnection
    private let sniffer: LocalSniffer
    private var closed = false
    /// Prévient le compteur que la connexion est finie, pour qu'il lâche sa
    /// référence (sans quoi les relais s'empileraient indéfiniment en mémoire).
    var onClose: (() -> Void)?

    init?(client: NWConnection, runtime: LocalRuntime, queue: DispatchQueue) {
        guard let port = NWEndpoint.Port(rawValue: runtime.upstreamPort) else { return nil }
        self.client = client
        self.server = NWConnection(host: NWEndpoint.Host("127.0.0.1"), port: port, using: .tcp)
        self.sniffer = LocalSniffer(runtime: runtime)

        server.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .ready:
                self.pumpUp()
                self.pumpDown()
            case .failed, .cancelled:
                self.close()
            default:
                break
            }
        }
        server.start(queue: queue)
        client.start(queue: queue)
    }

    private func close() {
        guard !closed else { return }
        closed = true
        sniffer.finish()
        client.cancel()
        server.cancel()
        onClose?()
        onClose = nil
    }

    /// Le relais n'est retenu que par le compteur : quand celui-ci le lâche (arrêt
    /// du comptage), il faut couper les deux bouts, pas seulement oublier l'objet.
    deinit { client.cancel(); server.cancel() }

    /// Client → runtime. On ne lit rien : la requête ne porte aucun compteur.
    private func pumpUp() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self, !self.closed else { return }
            if let d = data, !d.isEmpty {
                self.server.send(content: d, completion: .contentProcessed { if $0 != nil { self.close() } })
            }
            if error != nil { self.close(); return }
            if isComplete {
                // Demi-fermeture : on propage la fin d'envoi sans couper la réponse,
                // pour les clients qui ferment leur sens montant avant de lire.
                self.server.send(content: nil, contentContext: .finalMessage,
                                 isComplete: true, completion: .contentProcessed { _ in })
                return
            }
            self.pumpUp()
        }
    }

    /// Runtime → client : relais **et** comptage au passage.
    private func pumpDown() {
        server.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self, !self.closed else { return }
            if let d = data, !d.isEmpty {
                self.sniffer.consume(d)
                self.client.send(content: d, completion: .contentProcessed { if $0 != nil { self.close() } })
            }
            if isComplete || error != nil {
                // Fermer seulement après le départ des derniers octets : cancel() jetterait les envois
                // en attente (réponse « Connection: close » amputée de sa fin → IncompleteRead côté client).
                self.client.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                 completion: .contentProcessed { _ in self.close() })
                return
            }
            self.pumpDown()
        }
    }
}

/// Le compteur : un écouteur sur la BOUCLE LOCALE par runtime, qui renvoie tout au
/// runtime réel. Tant qu'il est désactivé, aucun port n'est ouvert.
final class LocalCounter {
    static let shared = LocalCounter()

    private var listeners: [LocalRuntime: NWListener] = [:]
    private var relays: [ObjectIdentifier: LocalRelay] = [:]
    private let queue = DispatchQueue(label: "com.hugo.claudeusagewidget.localcounter")
    /// `listeners` et `relays` sont touchés depuis la file du réseau ET depuis le
    /// thread principal (menu) → un verrou, court et non contendu.
    private let lock = NSLock()

    /// Les runtimes dont l'écouteur tourne vraiment (un port déjà pris n'y est pas).
    var running: [LocalRuntime] {
        lock.lock(); defer { lock.unlock() }
        return listeners.keys.sorted { $0.rawValue < $1.rawValue }
    }

    func apply(enabled: Bool) { enabled ? start() : stop() }

    private func start() {
        for rt in LocalRuntime.allCases where !running.contains(rt) {
            guard let port = NWEndpoint.Port(rawValue: rt.counterPort) else { continue }
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            // On se lie explicitement à 127.0.0.1 : le compteur ne doit JAMAIS être
            // joignable depuis le réseau, il relaie un service local sans auth.
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
            // Pas de `on: port` : combiné à requiredLocalEndpoint, il lève EINVAL.
            guard let l = try? NWListener(using: params) else {
                Fetcher.dbg("compteur local \(rt.rawValue) : port \(rt.counterPort) indisponible")
                continue
            }
            l.newConnectionHandler = { [weak self] conn in
                guard let self = self,
                      let relay = LocalRelay(client: conn, runtime: rt, queue: self.queue)
                else { conn.cancel(); return }
                // Retenu le temps de la connexion : sans ça le relais serait libéré
                // aussitôt créé et la connexion mourrait. Relâché à la fermeture.
                let id = ObjectIdentifier(relay)
                relay.onClose = { [weak self] in
                    guard let self = self else { return }
                    self.lock.lock(); self.relays[id] = nil; self.lock.unlock()
                }
                self.lock.lock(); self.relays[id] = relay; self.lock.unlock()
            }
            l.stateUpdateHandler = { [weak self] st in
                if case .failed(let e) = st {
                    Fetcher.dbg("compteur local \(rt.rawValue) en échec : \(e)")
                    guard let self = self else { return }
                    self.lock.lock()
                    let dead = self.listeners.removeValue(forKey: rt)
                    self.lock.unlock()
                    dead?.cancel()
                }
            }
            l.start(queue: queue)
            lock.lock(); listeners[rt] = l; lock.unlock()
        }
    }

    private func stop() {
        lock.lock()
        let ls = listeners
        listeners.removeAll()
        relays.removeAll()
        lock.unlock()
        ls.values.forEach { $0.cancel() }
    }
}

/// Détection des runtimes locaux et de leurs modèles chargés. Indépendant du
/// comptage : la section s'affiche dès qu'un runtime répond, même sans compteur.
enum LocalRuntimes {
    struct Reading {
        var detected: [LocalRuntime] = []
        var loaded: [LocalRuntime: [String]] = [:]
        var expiry: [LocalRuntime: [String: Double]] = [:]
    }

    /// `expires_at` d'Ollama : ISO 8601 avec fractions de seconde et fuseau.
    private static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    /// Appel synchrone et bref — on tourne déjà sur une file de fond, et un runtime
    /// absent doit coûter le délai le plus court possible (port fermé = refus
    /// immédiat, pas d'attente du délai de garde).
    private static func get(_ rt: LocalRuntime, path: String? = nil) -> [String: Any]? {
        guard let url = URL(string: rt.upstreamBase + (path ?? rt.probePath)) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2
        var out: [String: Any]?
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            guard (resp as? HTTPURLResponse)?.statusCode == 200, let data = data else { return }
            out = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }.resume()
        _ = sem.wait(timeout: .now() + 3)
        return out
    }

    static func probe() -> Reading {
        var r = Reading()
        for rt in LocalRuntime.allCases {
            switch rt {
            case .ollama:
                guard let obj = get(rt) else { continue }
                r.detected.append(rt)
                // `/api/ps` ne liste QUE les modèles résidents en mémoire.
                let models = (obj["models"] as? [[String: Any]]) ?? []
                r.loaded[rt] = models.compactMap { $0["name"] as? String }
                for m in models {
                    if let n = m["name"] as? String, let e = m["expires_at"] as? String,
                       let d = parseDate(e) {
                        r.expiry[rt, default: [:]][n] = d.timeIntervalSince1970
                    }
                }
            case .lmstudio:
                if let obj = get(rt) {
                    r.detected.append(rt)
                    // `/api/v0/models` liste tout le catalogue : on filtre sur l'état.
                    let models = (obj["data"] as? [[String: Any]]) ?? []
                    r.loaded[rt] = models
                        .filter { ($0["state"] as? String) == "loaded" }
                        .compactMap { $0["id"] as? String }
                } else if get(rt, path: "/v1/models") != nil {
                    // LM Studio trop ancien pour `/api/v0` : le serveur est bien là, on
                    // le signale. Pas de liste de modèles chargés pour autant — `/v1`
                    // ne publie pas d'état, et deviner vaut moins que ne rien dire.
                    r.detected.append(rt)
                }
            }
        }
        return r
    }
}
// MARK: - Tokens consommés (via ccusage)

enum Ccusage {
    private static func num(_ any: Any?) -> Double? {
        if let n = any as? NSNumber { return n.doubleValue }
        return nil
    }

    private static func binary() -> String? {
        for p in ["/opt/homebrew/bin/ccusage", "/usr/local/bin/ccusage", "/opt/homebrew/bin/bunx"] {
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    /// Dossiers Codex lus par ccusage : `~/.codex` (ou $CODEX_HOME) + le registre des runs
    /// `codex exec --ephemeral`, que Codex n'enregistre pas et que le shim `codex-shim`
    /// écrit au même format dans `~/.codex-ephemeral`. ccusage accepte une liste séparée par
    /// des virgules et tarife les deux de la même façon.
    private static func codexHomes() -> String {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = [env["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.codex"]
        let ledger = env["CODEX_EPHEMERAL_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.codex-ephemeral"
        if FileManager.default.fileExists(atPath: ledger) { dirs.append(ledger) }
        return dirs.joined(separator: ",")
    }

    private static func run(_ args: [String], extraEnv: [String: String] = [:]) -> [String: Any]? {
        guard let bin = binary() else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = (bin.hasSuffix("/bunx") ? ["ccusage"] : []) + args
        // ccusage est un script `#!/usr/bin/env node` : il lui faut `node` dans le PATH.
        // Lancé via LaunchAgent/`open`, le widget hérite d'un PATH minimal (/usr/bin:/bin)
        // sans Homebrew → `env node` échoue. On préfixe donc le PATH avec les dossiers
        // bin habituels (et celui de ccusage lui-même, où node est généralement installé).
        var env = ProcessInfo.processInfo.environment
        let extra = [(bin as NSString).deletingLastPathComponent, "/opt/homebrew/bin", "/usr/local/bin"]
            .joined(separator: ":")
        env["PATH"] = extra + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        env.merge(extraEnv) { $1 }
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice   // un tube jamais lu, une fois plein, bloquerait ccusage
        do { try p.run() } catch { return nil }
        let kill = DispatchWorkItem { p.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: kill)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); kill.cancel()
        guard p.terminationStatus == 0 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    struct Data {
        var todayCost: Double?          // Claude, coût du jour
        var todayTokens: Double?        // Claude, tokens du jour
        var codexTodayCost: Double?     // Codex, coût du jour
        var codexTodayTokens: Double?   // Codex, tokens du jour
        // Ventilation Claude par type de token (pour l'infobulle au survol).
        var todayInput: Double?
        var todayOutput: Double?
        var todayCacheWrite: Double?
        var todayCacheRead: Double?
        // Ventilation Codex (OpenAI) — input non caché / cache read / output.
        var codexTodayInput: Double?
        var codexTodayCacheRead: Double?
        var codexTodayOutput: Double?
        var codexTodayCacheWrite: Double?
        // Dollars par type de token.
        var claudeCosts: TokenCosts?
        var codexCosts: TokenCosts?
    }

    private static func dayString(_ offsetDays: Double) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd"
        return f.string(from: Date().addingTimeInterval(offsetDays * 24 * 3600))
    }

    static func read() -> Data {
        var d = Data()

        // IMPORTANT : `claude daily` (Claude SEUL), pas `daily` (= tous les agents
        // confondus, qui inclurait Codex/autres et le compterait en double).
        if let obj = run(["claude", "daily", "--since", dayString(0), "--json", "--breakdown"]) { addClaude(obj, to: &d) }
        // Sous-commande absente sur les vieilles ccusage → champs nil.
        // Runs `--ephemeral` compris (cf. `codexHomes`).
        if let obj = run(["codex", "daily", "--since", dayString(0), "--json"],
                         extraEnv: ["CODEX_HOME": codexHomes()]) { addCodex(obj, to: &d) }
        return d
    }

    /// Claude : coût API équivalent et tokens du jour, ventilés modèle par modèle (chacun
    /// a son propre tarif de cache lu).
    static func addClaude(_ obj: [String: Any], to d: inout Data) {
        guard let daily = obj["daily"] as? [[String: Any]] else { return }
        func sum(_ k: String) -> Double { daily.reduce(0.0) { $0 + (num($1[k]) ?? 0) } }
        d.todayCost = sum("totalCost")
        d.todayTokens = sum("totalTokens")
        d.todayInput = sum("inputTokens")
        d.todayOutput = sum("outputTokens")
        d.todayCacheWrite = sum("cacheCreationTokens")
        d.todayCacheRead = sum("cacheReadTokens")
        var costs = TokenCosts()
        for m in daily.flatMap({ $0["modelBreakdowns"] as? [[String: Any]] ?? [] }) {
            func n(_ k: String) -> Double { num(m[k]) ?? 0 }
            // `cacheCreation1hTokens` : ccusage ≥ 20.0.49. Plus ancienne, elle tarifait
            // tout le cache écrit à 1,25× : le même poids redonne donc bien SON total.
            let write = n("cacheCreationTokens"), hour = n("cacheCreation1hTokens")
            costs.add(cost: n("cost"), input: n("inputTokens"), output: n("outputTokens") * 5,
                      cacheWrite: (write - hour) * 1.25 + hour * 2,
                      cacheRead: n("cacheReadTokens") * PriceRatio.claudeCacheRead(m["modelName"] as? String ?? ""))
        }
        d.claudeCosts = costs
    }

    /// Codex : clé de coût `costUSD` (≠ `totalCost` côté Claude). Deux formats :
    ///  - ccusage < 20 : `cachedInputTokens` est un SOUS-ENSEMBLE de `inputTokens` ;
    ///  - ccusage ≥ 20 : `inputTokens` est déjà net, à côté de `cacheReadTokens` et
    ///    `cacheCreationTokens`.
    /// `reasoningOutputTokens` ⊂ `outputTokens` : déjà compté.
    static func addCodex(_ obj: [String: Any], to d: inout Data) {
        guard let daily = obj["daily"] as? [[String: Any]] else { return }
        func tokens(_ m: [String: Any]) -> (input: Double, output: Double, write: Double, read: Double) {
            let input = num(m["inputTokens"]) ?? 0, output = num(m["outputTokens"]) ?? 0
            if let cached = num(m["cachedInputTokens"]) { return (max(0, input - cached), output, 0, cached) }
            return (input, output, num(m["cacheCreationTokens"]) ?? 0, num(m["cacheReadTokens"]) ?? 0)
        }
        let days = daily.map(tokens)
        d.codexTodayCost = daily.reduce(0.0) { $0 + (num($1["costUSD"]) ?? 0) }
        d.codexTodayTokens = daily.reduce(0.0) { $0 + (num($1["totalTokens"]) ?? 0) }
        d.codexTodayInput = days.reduce(0) { $0 + $1.input }
        d.codexTodayOutput = days.reduce(0) { $0 + $1.output }
        d.codexTodayCacheWrite = days.reduce(0) { $0 + $1.write }
        d.codexTodayCacheRead = days.reduce(0) { $0 + $1.read }
        var costs = TokenCosts()
        for day in daily {
            // ponytail: ccusage ne donne qu'un coût par JOUR, pas par modèle : tous pèsent
            // comme s'ils avaient le même prix d'input. Exact à un modèle, approché à
            // plusieurs ; à reprendre avec `modelBreakdowns` (rapport unifié de ccusage 20).
            var w = (i: 0.0, o: 0.0, w: 0.0, r: 0.0)
            for (model, v) in (day["models"] as? [String: [String: Any]]) ?? [:] {
                let t = tokens(v), ratio = PriceRatio.openAI(model)
                w.i += t.input; w.o += t.output * ratio.output; w.w += t.write * 1.25; w.r += t.read * ratio.cacheRead
            }
            costs.add(cost: num(day["costUSD"]) ?? 0, input: w.i, output: w.o, cacheWrite: w.w, cacheRead: w.r)
        }
        d.codexCosts = costs
    }
}

// MARK: - Quotas Codex (fenêtre 5 h + hebdo)

/// Quotas Codex (OpenAI) lus à partir de DEUX sources locales, dont on garde — pour
/// CHAQUE fenêtre — la lecture au timestamp le plus récent :
///  1. les sessions du **CLI** Codex (`~/.codex/sessions/.../rollout-*.jsonl`) :
///     events `rate_limits` de type « codex » avec `primary` (5 h) / `secondary` (hebdo) ;
///  2. la base de l'**app** Codex (`~/.codex/logs_2.sqlite`, table `logs`) : en-têtes
///     `X-Codex-Primary/Secondary-Used-Percent` + `…-Reset-At` de chaque réponse API.
/// Selon que tu utilises le terminal ou l'app, l'une ou l'autre est plus fraîche — on
/// prend toujours la plus récente. `used_percent` = % consommé → on affiche `100 − used`.
enum CodexLimits {
    /// `asOf` = horodatage du relevé retenu (la donnée Codex est passive : elle ne
    /// bouge que quand Codex fait un appel API, d'où l'intérêt d'afficher son âge).
    struct Snapshot { var fiveHour: Limit?; var sevenDay: Limit?; var plan: String?; var asOf: Date? }

    /// Une lecture datée : % consommé + reset par fenêtre, et le plan, si présents.
    private struct Reading {
        var epoch: Double
        var fiveHourUsed: Double?
        var fiveHourReset: Date?
        var weeklyUsed: Double?
        var weeklyReset: Date?
        var plan: String?
    }

    // MARK: Source 1 — sessions du CLI

    private static var sessionsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions")
    }

    private static func recentSessionFiles(_ n: Int) -> [URL] {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: sessionsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return [] }
        var files: [(URL, Date)] = []
        for case let url as URL in en where url.pathExtension == "jsonl" {
            let v = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            files.append((url, v?.contentModificationDate ?? .distantPast))
        }
        return files.sorted { $0.1 > $1.1 }.prefix(n).map { $0.0 }
    }

    /// Lectures issues de la queue (≤ 1 Mo) d'un fichier de session.
    private static func cliReadings(_ url: URL) -> [Reading] {
        // La queue peut commencer au milieu d’un caractère UTF-8 ; seule cette
        // première ligne incomplète doit être ignorée, pas tout le relevé.
        guard let text = tailText(url.path) else { return [] }
        var out: [Reading] = []
        for line in text.split(separator: "\n") where line.contains("rate_limits") {
            guard let d = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let ts = obj["timestamp"] as? String, let epoch = isoEpoch(ts),
                  let payload = obj["payload"] as? [String: Any],
                  let rl = payload["rate_limits"] as? [String: Any] else { continue }
            if let id = rl["limit_id"] as? String, id != "codex" { continue }
            var r = Reading(epoch: epoch)
            // On classe chaque fenêtre par sa DURÉE (`window_minutes`), pas par sa
            // position, qui peut varier selon le compte et le budget renvoyé.
            for key in ["primary", "secondary"] {
                guard let w = rl[key] as? [String: Any],
                      let used = (w["used_percent"] as? NSNumber)?.doubleValue else { continue }
                let mins = (w["window_minutes"] as? NSNumber)?.doubleValue
                let reset = (w["resets_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                classify(used: used, windowMinutes: mins, reset: reset, into: &r)
            }
            r.plan = (rl["plan_type"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            out.append(r)
        }
        return out
    }

    // MARK: Source 2 — base sqlite de l'app

    /// Dernière réponse API portant des en-têtes `X-Codex-*` dans `logs_2.sqlite`.
    private static func appReading() -> Reading? {
        let db = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/logs_2.sqlite").path
        guard FileManager.default.fileExists(atPath: db) else { return nil }
        // On ne scanne que les 3000 lignes les plus récentes (index sur ts) : un en-tête
        // de rate-limit apparaît sur chaque réponse, il y en a donc forcément un récent.
        // Délimiteur texte (un caractère de contrôle ne survit pas à la sortie sqlite3).
        let sep = "<<<CUWSEP>>>"
        let sql = """
        SELECT ts || '\(sep)' || feedback_log_body FROM \
        (SELECT ts, id, feedback_log_body FROM logs ORDER BY ts DESC, id DESC LIMIT 3000) \
        WHERE feedback_log_body LIKE '%X-Codex-Primary-Used-Percent%' ORDER BY ts DESC LIMIT 1;
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = ["-readonly", db, sql]
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let s = String(data: data, encoding: .utf8),
              let sepRange = s.range(of: sep),
              let epoch = Double(s[..<sepRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        let body = String(s[sepRange.upperBound...])
        // Codex a d'abord journalisé `"X-Codex-…":"v"`, puis `"x-codex-…": "v"` :
        // casse et espace après les deux-points ignorés.
        func hdr(_ key: String) -> String? {
            guard let r = body.range(of: "\"" + key + "\"\\s*:\\s*\"[^\"]*",
                                     options: [.regularExpression, .caseInsensitive]) else { return nil }
            return body[r].split(separator: "\"", omittingEmptySubsequences: false).last.map(String.init)
        }
        var r = Reading(epoch: epoch)
        // Même principe que côté CLI : on classe par durée de fenêtre, pas par position.
        for pfx in ["Primary", "Secondary"] {
            guard let used = hdr("X-Codex-\(pfx)-Used-Percent").flatMap(Double.init) else { continue }
            let mins = hdr("X-Codex-\(pfx)-Window-Minutes").flatMap(Double.init)
            let reset = hdr("X-Codex-\(pfx)-Reset-At").flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }
            classify(used: used, windowMinutes: mins, reset: reset, into: &r)
        }
        r.plan = hdr("X-Codex-Plan-Type")
        return r
    }

    /// Range une fenêtre (used_percent + window_minutes + reset) dans le bon créneau de
    /// `r` selon sa DURÉE : < 1 jour → fenêtre courte (5 h), sinon → hebdo. Robuste au
    /// passage de Codex à une fenêtre unique hebdomadaire.
    private static func classify(used: Double, windowMinutes: Double?, reset: Date?, into r: inout Reading) {
        if let m = windowMinutes, m > 0, m < 1440 {
            r.fiveHourUsed = used; r.fiveHourReset = reset
        } else {
            r.weeklyUsed = used; r.weeklyReset = reset
        }
    }

    // MARK: Agrégation

    private static func isoEpoch(_ s: String) -> Double? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d.timeIntervalSince1970 }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)?.timeIntervalSince1970
    }

    static func read(now: Date = Date()) -> Snapshot {
        var readings: [Reading] = []
        for url in recentSessionFiles(8) { readings += cliReadings(url) }   // source CLI
        if let r = appReading() { readings.append(r) }                      // source app

        var snap = Snapshot()
        // La lecture la plus FRAÎCHE qui porte au moins une fenêtre reflète la structure
        // ACTUELLE des quotas Codex. On ne montre QUE ses fenêtres : sinon un vieux relevé
        // provenant d’une autre structure de limites ferait réapparaître une fenêtre
        // qui n'existe plus. Ça ignore aussi les events « crédits » à fenêtres nulles.
        if let ref = readings
            .filter({ $0.fiveHourUsed != nil || $0.weeklyUsed != nil })
            .max(by: { $0.epoch < $1.epoch }) {
            snap.fiveHour = ref.fiveHourUsed.map { Limit(utilization: $0, resetsAt: ref.fiveHourReset).freshened(now: now) }
            snap.sevenDay = ref.weeklyUsed.map { Limit(utilization: $0, resetsAt: ref.weeklyReset).freshened(now: now) }
            snap.asOf = Date(timeIntervalSince1970: ref.epoch)
        }
        snap.plan = readings.filter { $0.plan != nil }.max(by: { $0.epoch < $1.epoch })?.plan
        return snap
    }
}

// MARK: - Helpers d'affichage

enum UI {

    /// Format compact : 1 234 567 → « 1 M », 3 900 000 000 → « 3,90 Md » (« 3.90 B » en anglais).
    static func humanTokens(_ n: Double) -> String {
        if n >= 1e9 { return String(format: "%.2f", locale: I18n.locale, n / 1e9) + I18n.t(" B", " Md") }
        if n >= 1e6 { return String(format: "%.0f", n / 1e6) + " M" }
        if n >= 1e3 { return String(format: "%.0f", n / 1e3) + " k" }
        return String(format: "%.0f", n)
    }

    /// « 59 % » en français (espace insécable), « 59% » en anglais.
    static func pct(_ v: Double) -> String { String(format: "%.0f", v) + I18n.t("%", "\u{A0}%") }

    /// Temps restant avant qu'un modèle local soit déchargé de la mémoire.
    /// Ollama renvoie une date à des siècles pour `keep_alive: -1` → « ∞ ».
    static func localTTL(_ expiry: Double?, now: Date = Date()) -> String {
        guard let expiry else { return "⏳ —" }
        let left = Int(expiry - now.timeIntervalSince1970)
        if left > 365 * 86_400 { return "⏳ ∞" }
        if left <= 0 { return I18n.t("⏳ unloading", "⏳ déchargement") }
        if left >= 3600 { return String(format: "⏳ %d h %02d", left / 3600, (left % 3600) / 60) }
        if left >= 60 { return String(format: "⏳ %d min %02d", left / 60, left % 60) }
        return "⏳ \(left) s"
    }

    /// Durée compacte (écoulée ou restante) : « 42 s », « 7 min », « 10 h 53 », « 2 j 4 h ».
    static func elapsed(_ s: Double) -> String {
        let t = Int(max(0, s))
        if t >= 86_400 { return "\(t / 86_400) " + I18n.t("d", "j") + " \((t % 86_400) / 3600) h" }
        if t >= 3600 { return String(format: "%d h %02d", t / 3600, (t % 3600) / 60) }
        if t >= 60 { return "\(t / 60) min" }
        return "\(t) s"
    }

    static func humanCost(_ c: Double, decimals: Int = 0) -> String {
        "$" + String(format: "%.\(decimals)f", c)
    }

    /// Coût de fin de journée au rythme observé depuis minuit. Rien avant 2 h du matin :
    /// 20 $ dépensés à 0 h 18 donneraient « ≈ $1600 à minuit ».
    static func projectedCost(spentSoFar: Double, now: Date = Date()) -> Double? {
        let elapsed = now.timeIntervalSince(Calendar.current.startOfDay(for: now))
        return elapsed < 7200 ? nil : spentSoFar * max(1, 86_400 / elapsed)
    }

    /// Ancienneté relative d'une date passée : « à l'instant », « il y a 8 min »,
    /// « il y a 11 h 23 ».
    static func agoText(_ date: Date) -> String {
        let secs = Int(Date().timeIntervalSince(date))
        if secs < 90 { return I18n.t("just now", "à l’instant") }
        if secs < 3600 { let m = secs / 60; return I18n.t("\(m) min ago", "il y a \(m) min") }
        let h = secs / 3600, m = secs % 3600 / 60
        let hm = m > 0 ? "\(h) h \(String(format: "%02d", m))" : "\(h) h"
        return I18n.t("\(hm) ago", "il y a \(hm)")
    }

    /// Seuils communs à la barre, au menu et au widget : ceux que publie l'API d'usage
    /// (`meter` : alerte à 75 % consommés, critique à 90 %).
    static func color(forRemaining r: Double) -> NSColor {
        r <= 10 ? .systemRed : r <= 25 ? .systemOrange : .systemGreen
    }

    /// Texte : neutre quand tout va bien, coloré seulement en alerte. Teintes plus
    /// contrastées que `systemOrange` / `systemRed`, illisibles en petit sur fond clair.
    static func textColor(forRemaining r: Double) -> NSColor {
        r <= 10 ? critical : r <= 25 ? warning : .labelColor
    }
    /// Gris des lignes du menu. Pas `secondaryLabelColor` : prévu pour la transparence des
    /// menus, il sort presque noir sur les lignes qui contiennent aussi une image.
    static let secondary = NSColor(name: nil) { a in
        a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.68) : NSColor(white: 0, alpha: 0.62)
    }
    static let warning = dynamic(light: 0xA84A00, dark: 0xFFB340)
    static let critical = dynamic(light: 0xC4161C, dark: 0xFF6B62)
    private static func dynamic(light: Int, dark: Int) -> NSColor {
        NSColor(name: nil) { a in
            let v = a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(v >> 16) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        }
    }

    /// « À ce rythme : vide jeu. 31 vers 17 h ». À moins d'un jour, l'heure est précise.
    static func paceText(_ empty: Date, now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = I18n.locale
        if empty.timeIntervalSince(now) < 86_400 {
            f.dateFormat = "HH:mm"
            let day = Calendar.current.isDate(empty, inSameDayAs: now) ? "" : I18n.t("tomorrow ", "demain ")
            return I18n.t("At this pace: empty \(day)at ", "À ce rythme : vide \(day)à ") + f.string(from: empty)
        }
        f.dateFormat = I18n.t("EEE d 'around' HH:00", "EEE d 'vers' H 'h'")
        return I18n.t("At this pace: empty ", "À ce rythme : vide ") + f.string(from: empty)
    }

    /// Barre de progression texte : la portion pleine = ce qu'il RESTE.
    static func bar(remaining: Double, width: Int = 10) -> (filled: Int, empty: Int) {
        let filled = Int((remaining / 100.0 * Double(width)).rounded())
        let clamped = max(0, min(width, filled))
        return (clamped, width - clamped)
    }

    static func resetText(_ date: Date?) -> String {
        guard let d = date else { return "—" }
        let cal = Calendar.current
        let hm = DateFormatter()
        hm.locale = I18n.locale
        hm.dateFormat = "HH:mm"
        let time = hm.string(from: d)

        let day: String
        if cal.isDateInToday(d) { day = I18n.t("today at \(time)", "aujourd’hui à \(time)") }
        else if cal.isDateInTomorrow(d) { day = I18n.t("tomorrow at \(time)", "demain à \(time)") }
        else {
            let df = DateFormatter()
            df.locale = I18n.locale
            df.dateFormat = I18n.t("EEE, MMM d 'at' HH:mm", "EEE d MMM 'à' HH:mm")
            day = df.string(from: d)
        }

        let left = d.timeIntervalSinceNow
        let rel = left < 60 ? I18n.t("now", "imminent") : I18n.t("in ", "dans ") + elapsed(left)
        return I18n.t("resets \(day) · \(rel)", "reset \(day) · \(rel)")
    }
}

// MARK: - App

/// Logos téléchargés et embarqués : aucun chargement réseau dans l'interface.
enum ProviderIcons {
    /// Fichier embarqué ou, à défaut, symbole système. Tout est teinté à la couleur du
    /// texte (les logos Codex et OpenRouter sont noirs), sauf Claude, qui a sa couleur.
    static func image(_ id: String, size: CGFloat = 16, appearance: NSAppearance? = nil) -> NSImage? {
        let files = ["claude": "claude.ico", "codex": "codex.png", "openrouter": "openrouter.png"]
        let symbols = ["ollama": "cloud", "alibaba": "cloud", "local": "desktopcomputer", "switches": "arrow.left.arrow.right"]
        let directories = [Bundle.main.resourceURL?.appendingPathComponent("ProviderIcons"),
                           URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("ProviderIcons")]
        // `.lazy` : sans lui, la copie des sources (~/Documents) était lue aussi → demande d'accès macOS bloquant le lancement.
        let logo = files[id].flatMap { file in
            directories.lazy.compactMap({ $0 }).compactMap({ NSImage(contentsOf: $0.appendingPathComponent(file)) }).first
        }
        guard let source = logo ?? NSImage(systemSymbolName: symbols[id] ?? "network", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .medium)) else { return nil }
        let image = NSImage(size: NSSize(width: size, height: size))
        let draw = {
            image.lockFocus()
            let scale = min(size / source.size.width, size / source.size.height)
            let rect = NSRect(x: (size - source.size.width * scale) / 2, y: (size - source.size.height * scale) / 2,
                              width: source.size.width * scale, height: source.size.height * scale)
            source.draw(in: rect)
            if id != "claude" {
                NSColor.labelColor.setFill()
                NSRect(x: 0, y: 0, width: size, height: size).fill(using: .sourceIn)
            }
            image.unlockFocus()
        }
        if let appearance = appearance { appearance.performAsCurrentDrawingAppearance(draw) } else { draw() }
        return image
    }
    static func attachment(_ id: String, size: CGFloat = 14, appearance: NSAppearance? = nil) -> NSAttributedString {
        guard let image = image(id, size: size, appearance: appearance) else { return NSAttributedString(string: "") }
        let attachment = NSTextAttachment()
        attachment.image = image; attachment.bounds = NSRect(x: 0, y: -3, width: size, height: size)
        return NSAttributedString(attachment: attachment)
    }
}

/// Bureau miniature : reprend le fond d'écran du Mac quand il est disponible.
final class MacDesktopPreview: NSView {
    private let wallpaper = NSScreen.main.flatMap { NSWorkspace.shared.desktopImageURL(for: $0) }
        .flatMap { NSImage(contentsOf: $0) }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func draw(_ dirtyRect: NSRect) {
        if let image = wallpaper, image.size.width > 0, image.size.height > 0 {
            let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
            let size = NSSize(width: bounds.width / scale, height: bounds.height / scale)
            let crop = NSRect(x: (image.size.width - size.width) / 2,
                              y: (image.size.height - size.height) / 2, width: size.width, height: size.height)
            image.draw(in: bounds, from: crop, operation: .sourceOver, fraction: 1)
        } else {
            NSGradient(colors: [NSColor(red: 0.10, green: 0.18, blue: 0.48, alpha: 1),
                                NSColor(red: 0.48, green: 0.32, blue: 0.78, alpha: 1),
                                NSColor(red: 0.98, green: 0.61, blue: 0.48, alpha: 1)])?.draw(in: bounds, angle: 35)
            let wave = NSBezierPath()
            wave.move(to: .zero)
            wave.line(to: NSPoint(x: bounds.width, y: 0))
            wave.line(to: NSPoint(x: bounds.width, y: bounds.height * 0.65))
            wave.curve(to: NSPoint(x: 0, y: bounds.height * 0.3),
                       controlPoint1: NSPoint(x: bounds.width * 0.65, y: bounds.height * 0.95),
                       controlPoint2: NSPoint(x: bounds.width * 0.25, y: bounds.height * 0.05))
            wave.close()
            NSColor(red: 0.16, green: 0.12, blue: 0.48, alpha: 0.45).setFill()
            wave.fill()
        }
    }
}

/// Interrupteur dont l'état reste lisible même dans une fenêtre inactive.
/// NSButton conserve la gestion du clic, du clavier et de l'accessibilité.
final class PrefSwitch: NSButton {
    override init(frame: NSRect) {
        super.init(frame: frame)
        setButtonType(.switch)
        title = ""
        isBordered = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var intrinsicContentSize: NSSize { NSSize(width: 34, height: 20) }
    override var state: NSControl.StateValue { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let track = bounds.insetBy(dx: 1, dy: 1)
        let on = state == .on
        let color: NSColor = on ? .controlAccentColor : .tertiaryLabelColor
        if isEnabled { color.setFill() } else { color.withAlphaComponent(0.4).setFill() }
        NSBezierPath(roundedRect: track, xRadius: track.height / 2, yRadius: track.height / 2).fill()
        let size = track.height - 4
        let x = on ? track.maxX - size - 2 : track.minX + 2
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: x, y: track.minY + 2, width: size, height: size)).fill()
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9).fill()
    }
    override var focusRingMaskBounds: NSRect { bounds }
}

/// Carte arrondie des préférences ; les couleurs suivent l'apparence (clair/sombre).
final class PrefCard: NSView {
    var fill: NSColor = NSColor.labelColor.withAlphaComponent(0.04)
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.cornerRadius = 8; layer?.borderWidth = 0.5
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fill.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// Copie les lignes déjà rendues du vrai menu, sans déplacer ses vues ni ses actions.
/// Un document retourné donne un aperçu défilable même avec beaucoup de fournisseurs.
final class MenuPreviewDocument: NSView {
    override var isFlipped: Bool { true }
    
    init(items: [NSMenuItem]) {
        let width = max(CGFloat(250), (items.compactMap { $0.view?.frame.width }.max() ?? 0) + 16)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 0))
        var y: CGFloat = 8
        for item in items {
            if item.isSeparatorItem {
                let line = NSBox(frame: NSRect(x: 14, y: y + 4, width: width - 28, height: 1))
                line.boxType = .separator
                addSubview(line)
                y += 10
            } else if let original = item.view {
                let row = NSView(frame: NSRect(x: 8, y: y, width: width - 16, height: original.frame.height))
                for field in original.subviews.compactMap({ $0 as? NSTextField }) {
                    let copy = NSTextField(labelWithAttributedString: field.attributedStringValue)
                    copy.maximumNumberOfLines = field.maximumNumberOfLines
                    copy.lineBreakMode = field.lineBreakMode
                    copy.preferredMaxLayoutWidth = field.preferredMaxLayoutWidth
                    copy.frame = field.frame
                    copy.isSelectable = false
                    copy.toolTip = field.toolTip
                    row.addSubview(copy)
                }
                row.toolTip = original.toolTip
                addSubview(row)
                y += row.frame.height
            } else {
                let title = item.title + (item.submenu == nil ? "" : "  ›")
                if item.identifier?.rawValue == "alibaba-login" {
                    let button = NSButton(title: title, target: item.target, action: item.action)
                    button.isBordered = false
                    button.alignment = .left
                    button.isEnabled = item.isEnabled
                    button.font = NSFont.menuFont(ofSize: 13)
                    button.frame = NSRect(x: 24, y: y + 3, width: width - 48, height: 20)
                    button.toolTip = item.toolTip
                    addSubview(button)
                    y += 26
                    continue
                }
                let field = NSTextField(labelWithString: title)
                field.font = NSFont.menuFont(ofSize: 13)
                if let rich = item.attributedTitle { field.attributedStringValue = rich }
                field.frame = NSRect(x: 24, y: y + 3, width: width - 48, height: 20)
                addSubview(field)
                if !item.keyEquivalent.isEmpty {
                    let key = NSTextField(labelWithString: "⌘" + item.keyEquivalent.uppercased())
                    key.font = field.font; key.textColor = .secondaryLabelColor; key.alignment = .right
                    key.frame = NSRect(x: width - 64, y: y + 3, width: 40, height: 20)
                    addSubview(key)
                }
                y += 26
            }
        }
        frame.size.height = y + 8
        setAccessibilityLabel(I18n.t("Detailed menu preview", "Aperçu du menu détaillé"))
    }
    
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var timer: Timer?
    var resetTimer: Timer?
    /// Décompte des TTL locaux, actif seulement menu ouvert.
    var localTick: Timer?
    var localTimer: Timer?
    var menuOpen = false
    var pendingLocalRebuild = false
    var localProbing = false
    /// Lignes redessinées chaque seconde menu ouvert (TTL, GPU), sans reconstruire le menu.
    var liveRows: [(field: NSTextField, render: () -> NSAttributedString)] = []
    var lastUpdate: Date?
    var lastUsage: Usage?
    var lastFetchAt: Date?
    var nextAllowedFetch: Date?   // backoff : pas de fetch auto avant cette date
    var backoff: TimeInterval = 0
    var fetching = false
    /// Incident Claude en cours, gardé jusqu'au prochain relevé réussi : le menu est
    /// reconstruit chaque minute, un avis passé en argument disparaissait aussitôt.
    var claudeNotice: String?
    var appearanceObs: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem.button?.title = "Claude …"
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        rebuildMenu(loadingMessage: I18n.t("Loading…", "Chargement…"))
        // Affichage instantané depuis le cache (évite le « — » au lancement et
        // tient pendant un éventuel 429 le temps que le premier fetch réussisse).
        if let cached = Cache.load() {
            lastUsage = cached.usage
            lastUpdate = cached.savedAt
            updateTitle(cached.usage)
            rebuildMenu(usage: cached.usage)
            // Adopte l'état des bornes de reset SANS notifier : on ne signale pas un
            // reset survenu pendant que l'app était fermée (les notifs sont temps réel).
            ResetWatcher.process(cached.usage, notify: false)
            // Alimente aussi le widget : sans ça, un démarrage servi par le cache (ou
            // bloqué par la porte de fraîcheur / un 429) le laisserait vide.
            WidgetFeed.publish(cached.usage, updated: cached.savedAt)
        }
        Notifier.shared.configure()   // délégué + demande d'autorisation des notifs
        // Comptage local automatique, y compris si une ancienne préférence le désactivait.
        LocalCounter.shared.apply(enabled: true)        // Re-teinte les icônes quand la barre bascule clair ↔ sombre.
        appearanceObs = statusItem.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            guard let self, let u = self.lastUsage else { return }
            self.updateTitle(u)
            if !self.menuOpen { self.rebuildMenu(usage: u) }   // logos teintés selon l'apparence
        }
        refresh()
        // Cadence douce : l'endpoint /usage renvoie 429 sur appels rapprochés, et les
        // quotas 5h/hebdo bougent lentement. On rafraîchit en fond toutes les 10 min ;
        // à l'ouverture du menu on ne refetch QUE si les chiffres ont > 5 min (sinon on
        // affiche le cache). Résultat : `/usage` n'est quasiment jamais sur-sollicité.
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        // Vérif locale (sans réseau) du franchissement des heures de reset : permet de
        // notifier « ton quota est reparti » à l'heure dite même si tu n'utilises rien
        // et même hors ligne. Bon marché → toutes les 60 s.
        resetTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            if var u = self.lastUsage {
                ResetWatcher.process(u)
                if u.freshenClaude() {
                    self.lastUsage = u
                    WidgetFeed.publish(u, updated: self.lastUpdate ?? Date())
                    self.updateTitle(u)
                    if self.menuOpen { self.pendingLocalRebuild = true } else { self.rebuildMenu(usage: u) }
                }
            }
            self.refreshCodexLimits()
        }
        // Partie locale (TTL, GPU) : relevé léger (~0,15 s) pour que le menu s'ouvre à jour.
        localTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            if self?.menuOpen == false { self?.refreshLocal() }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        refreshCodexLimits()
        refresh()
        refreshLocal()
        var ticks = 0
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            ticks += 1
            // Jamais de reconstruction menu ouvert (il clignote) : on réécrit les lignes
            // vivantes sur place, et on re-sonde toutes les 5 s.
            if ticks % 5 == 0 { self.refreshLocal() }
            for r in self.liveRows { r.field.attributedStringValue = r.render() }
        }
        RunLoop.main.add(t, forMode: .common)   // .common : tourne pendant le suivi du menu
        localTick = t
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        localTick?.invalidate()
        localTick = nil
        if pendingLocalRebuild, let u = lastUsage {
            pendingLocalRebuild = false
            rebuildMenu(usage: u)
        }
    }

    private var codexReading = false

    /// Les journaux Codex sont locaux : leur lecture ne dépend ni de Claude ni du réseau.
    private func refreshCodexLimits() {
        guard !codexReading else { return }
        codexReading = true
        DispatchQueue.global().async {
            let limits = CodexLimits.read()
            let hit = OllamaLimits.lastRateLimit()
            DispatchQueue.main.async {
                self.codexReading = false
                guard var u = self.lastUsage else { return }
                if let hit, hit.date != u.ollamaLimitHit {
                    let isNew = u.ollamaLimitHit.map { hit.date > $0 } ?? true
                    u.ollamaLimitHit = hit.date; u.ollamaLimitModel = hit.model
                    // Pas de notif pour un vieux 429 découvert au lancement.
                    if isNew && Date().timeIntervalSince(hit.date) < 600 {
                        Notifier.shared.send(title: "⛔ Ollama cloud · " + I18n.t("limit reached", "limite atteinte"),
                                             body: (hit.model.map { $0 + " · " } ?? "") + I18n.t("Requests are refused (HTTP 429).", "Les requêtes sont refusées (HTTP 429)."))
                    }
                    self.lastUsage = u
                    Cache.save(u, at: self.lastUpdate ?? Date())
                    WidgetFeed.publish(u, updated: self.lastUpdate ?? Date())
                    self.updateTitle(u)
                    if self.menuOpen { self.pendingLocalRebuild = true } else { self.rebuildMenu(usage: u) }
                }
                let changed = u.codexAsOf != limits.asOf
                    || u.codexFiveHour?.utilization != limits.fiveHour?.utilization
                    || u.codexSevenDay?.utilization != limits.sevenDay?.utilization
                guard changed else { return }
                u.codexFiveHour = limits.fiveHour
                u.codexSevenDay = limits.sevenDay
                u.codexPlan = limits.plan
                u.codexAsOf = limits.asOf
                self.lastUsage = u
                Cache.save(u, at: self.lastUpdate ?? Date())
                ResetWatcher.process(u)
                WidgetFeed.publish(u, updated: self.lastUpdate ?? Date())
                self.updateTitle(u)
                if self.menuOpen { self.pendingLocalRebuild = true }
                else { self.rebuildMenu(usage: u) }
            }
        }
    }

    /// Ce qui change la FORME de la section locale (lignes en plus / en moins).
    private func localShape(_ u: Usage) -> String {
        let loaded = (u.localLoaded ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }
        let counted = (u.localByRuntime ?? [:]).sorted { $0.key < $1.key }
            .map { "\($0.key):\($0.value.keys.sorted())" }
        let procs = (u.localProcs ?? []).map { "\($0.pid)\($0.model)" }
        return "\(u.localDetected ?? [])|\(loaded)|\(counted)|\(procs)|\(u.llmSwitches ?? [])"
    }

    /// Relit SEULEMENT la partie locale (Ollama / LM Studio / GPU, sans réseau sortant).
    func refreshLocal() {
        guard ContentPref.visible("local") || ContentPref.visible("switches"),
              var u = lastUsage, !localProbing else { return }
        localProbing = true
        DispatchQueue.global(qos: .userInitiated).async {
            u.localDetected = nil; u.localLoaded = nil; u.localExpiry = nil
            u.localGPU = nil; u.localProcs = nil; u.llmSwitches = nil
            Fetcher.readLocal(into: &u)
            DispatchQueue.main.async {
                self.localProbing = false
                guard var cur = self.lastUsage else { return }
                let before = self.localShape(cur)
                cur.localDetected = u.localDetected
                cur.localLoaded = u.localLoaded
                cur.localExpiry = u.localExpiry
                cur.localByRuntime = u.localByRuntime
                cur.localGPU = u.localGPU
                cur.localProcs = u.localProcs
                cur.llmSwitches = u.llmSwitches
                self.lastUsage = cur
                if self.localShape(cur) == before { return }   // les lignes vivantes suffisent
                if self.menuOpen { self.pendingLocalRebuild = true } else { self.rebuildMenu(usage: cur) }
            }
        }
    }

    // MARK: Réseau

    @objc func refresh() { doRefresh(force: false) }      // timer + ouverture du menu
    @objc func forceRefresh() { doRefresh(force: true) }  // bouton « Rafraîchir »

    /// Au-delà de cette ancienneté, les chiffres sont considérés « à rafraîchir ».
    /// Les fenêtres 5 h / hebdo bougent lentement, donc 5 min suffisent largement —
    /// et ça évite de marteler `/usage` (qui renvoie 429 sur appels rapprochés) à
    /// chaque ouverture du menu.
    let freshFor: TimeInterval = 300

    func doRefresh(force: Bool) {
        refreshAddedProviders(force: force)
        let now = Date()
        // Un relevé en cours suffit. Au-delà de 3 min (délais réseau et ccusage dépassés),
        // il est tenu pour perdu.
        if fetching, let lf = lastFetchAt, now.timeIntervalSince(lf) < 180 { return }
        if !force {
            // Chiffres encore frais → on n'appelle PAS le réseau, on garde l'affichage.
            if let last = lastUpdate, now.timeIntervalSince(last) < freshFor { return }
            // Backoff : pas de fetch auto tant que la fenêtre de réessai n'est pas passée.
            if let next = nextAllowedFetch, now < next { return }
            // Garde-fou : deux déclencheurs quasi simultanés (lancement + ouverture).
            if let lf = lastFetchAt, now.timeIntervalSince(lf) < 15 { return }
        }
        lastFetchAt = now
        fetching = true
        Fetcher.fetch(previous: lastUsage) { [weak self] result in
            guard let self = self else { return }
            self.fetching = false
            switch result {
            case .ok(let usage):
                self.backoff = 0
                self.nextAllowedFetch = nil
                self.claudeNotice = nil
                self.lastUsage = usage
                self.lastUpdate = Date()
                Cache.save(usage, at: self.lastUpdate!)
                ResetWatcher.process(usage)   // détecte les reset → notif système
                WidgetFeed.publish(usage, updated: self.lastUpdate!)
                self.updateTitle(usage)
                self.rebuildMenu(usage: usage)
            case .partial(let usage, let message):
                // Backoff exponentiel : 1, 2, 4… min, plafonné à 30 min.
                self.backoff = self.backoff == 0 ? 60 : min(self.backoff * 2, 1800)
                self.nextAllowedFetch = Date().addingTimeInterval(self.backoff)
                // Un 429 (appels trop rapprochés) est BÉNIN : l'âge des chiffres, à côté de
                // « Rafraîchir », suffit. Seul un vrai souci est signalé.
                self.claudeNotice = message.contains("429") ? nil : I18n.t("Claude: \(message)", "Claude : \(message)")
                self.lastUsage = usage
                // Ne rajeunit pas les quotas Claude conservés depuis le cache.
                Cache.save(usage, at: self.lastUpdate ?? Date())
                ResetWatcher.process(usage)
                WidgetFeed.publish(usage, updated: self.lastUpdate ?? Date())
                self.updateTitle(usage)
                self.rebuildMenu(usage: usage)
            }
        }
    }

    // MARK: Titre de la barre de menus

    /// Icône SF Symbol monochrome, teintée à la couleur voulue et résolue pour
    /// l'apparence courante de la barre (donc blanche en barre sombre, etc.).
    private func iconImage(_ name: String, color: NSColor, appearance: NSAppearance) -> NSImage? {
        // Monochrome puis teinté : en palette, les symboles à plusieurs couches (calendrier)
        // sortent à demi transparents.
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold).applying(.preferringMonochrome())
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return nil }
        let image = NSImage(size: symbol.size)
        appearance.performAsCurrentDrawingAppearance {
            image.lockFocus()
            let rect = NSRect(origin: .zero, size: symbol.size)
            symbol.draw(in: rect)
            color.setFill()
            rect.fill(using: .sourceIn)
            image.unlockFocus()
        }
        return image
    }

    func updateTitle(_ usage: Usage) {
        defer { updatePreferencesPreview() }
        guard let button = statusItem.button else { return }
        let appearance = button.effectiveAppearance
        let mono = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        if let id = UserDefaults.standard.string(forKey: "customBarProvider"),
           let provider = AddedProviders.configs.first(where: { $0.id == id }) {
            let r = AddedProviders.readings.first { $0.id == id }
            var remaining = r?.remaining
            if provider.openRouter, let requests = r?.dailyRequestsRemaining,
               let limit = r?.dailyRequestLimit, limit > 0 {
                remaining = max(0, min(100, requests / limit * 100))
            }
            let value = remaining.map { UI.pct($0) }
                ?? r?.dailyCost.map { UI.humanCost($0, decimals: 2) } ?? "—"
            let color = r?.error == nil ? UI.textColor(forRemaining: remaining ?? 100) : UI.critical
            let title = NSMutableAttributedString()
            if provider.openRouter,
               let image = iconImage("calendar", color: color, appearance: appearance) {
                let attachment = NSTextAttachment()
                attachment.image = image
                attachment.bounds = NSRect(x: 0, y: (mono.capHeight - image.size.height) / 2,
                                           width: image.size.width, height: image.size.height)
                title.append(NSAttributedString(attachment: attachment))
                title.append(NSAttributedString(string: " ", attributes: [.font: mono]))
            }
            title.append(NSAttributedString(string: r?.error == nil ? value : "⚠︎",
                                            attributes: [.font: mono, .foregroundColor: color]))
            button.attributedTitle = title
            return
        }
        let s = NSMutableAttributedString()

        /// Une icône et un pourcentage par fenêtre. Une fenêtre absente (Ultra n'a pas de
        /// limite 5 h) ne s'affiche pas ; sans aucune donnée, un seul « — ».
        func segments(_ windows: [QuotaWindow]) {
            let shown: [(symbol: String, remaining: Double?)] = windows.isEmpty
                ? [("calendar", nil)] : windows.map { ($0.symbol, $0.limit.remaining) }
            for (i, w) in shown.enumerated() {
                if i > 0 { s.append(NSAttributedString(string: "   ", attributes: [.font: mono])) }
                let color = UI.textColor(forRemaining: w.remaining ?? 100)
                if let img = iconImage(w.symbol, color: color, appearance: appearance) {
                    let att = NSTextAttachment()
                    att.image = img
                    att.bounds = CGRect(x: 0, y: (mono.capHeight - img.size.height) / 2,
                                        width: img.size.width, height: img.size.height)
                    s.append(NSAttributedString(attachment: att))
                    s.append(NSAttributedString(string: " ", attributes: [.font: mono]))
                }
                s.append(NSAttributedString(string: w.remaining.map { UI.pct($0) } ?? "—",
                    attributes: [.font: mono, .foregroundColor: color]))
            }
        }

        // Fournisseur choisi dans les Réglages. Le coût suit le même fournisseur
        // pour que toute la barre parle de la même chose ; en mode cumul c'est le
        // total, cohérent avec le pied du menu déroulant.
        let cost: Double?
        switch BarPref.current {
        case .claude:
            // La barre ne montre que la limite générale : celles par modèle restent au menu.
            segments([QuotaWindow.short(usage.fiveHour), QuotaWindow.weekly(usage.sevenDay)].compactMap { $0 })
            cost = usage.todayCost
        case .codex:
            segments(usage.codexWindows)
            cost = usage.codexTodayCost
        case .ollama:
            if usage.ollamaAlert != nil || usage.ollamaError != nil {
                s.append(NSAttributedString(string: usage.ollamaAlert != nil ? "Ollama ⛔" : "Ollama ⚠︎", attributes: [.font: mono, .foregroundColor: UI.secondary]))
                cost = nil
                break
            }
            // Le coût Ollama porte sur 4 semaines, pas sur la journée : on n'en met
            // AUCUN dans la barre, qui parle du jour partout ailleurs.
            segments(usage.ollamaWindows)
            cost = nil
        case .total:
            cost = usage.totalTodayCost   // pas de quotas : seul l'argent s'additionne
        }

        if let cost = cost {
            s.append(NSAttributedString(string: (s.length > 0 ? "   " : "") + UI.humanCost(cost),
                attributes: [.font: mono, .foregroundColor: NSColor.labelColor]))
        } else if s.length == 0 {
            // Mode cumul sans ccusage : sans ce repli la barre serait VIDE, donc le
            // widget invisible et impossible à rouvrir pour changer d'option.
            s.append(NSAttributedString(string: "$—",
                attributes: [.font: mono, .foregroundColor: UI.secondary]))
        }
        button.attributedTitle = s
    }

    // MARK: Construction du menu déroulant

    /// Ligne d'affichage colorée et non grisée (NSTextField dans un view custom).
    private func displayItem(_ attr: NSAttributedString, indent: CGFloat = 20,
                             toolTip: String? = nil, wrapWidth: CGFloat? = nil) -> NSMenuItem {
        let item = NSMenuItem()
        let field = NSTextField(labelWithAttributedString: attr)
        field.isBezeled = false
        field.drawsBackground = false
        field.isEditable = false
        field.isSelectable = false
        field.sizeToFit()
        if let wrapWidth = wrapWidth {
            field.maximumNumberOfLines = 0
            field.lineBreakMode = .byWordWrapping
            field.preferredMaxLayoutWidth = wrapWidth
            let bounds = attr.boundingRect(with: NSSize(width: wrapWidth - 4, height: 10_000),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading])
            field.frame.size = NSSize(width: wrapWidth, height: ceil(bounds.height) + 2)
        }
        let width = max(menuInset * 2 + menuWidth, field.frame.width + indent + 14)
        // Resserre les lignes du mode compact, y compris dans l’aperçu des préférences.
        let verticalInset: CGFloat = DetailedMenuStyle.current == .compact ? 2 : 3
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: field.frame.height + verticalInset * 2))
        field.frame.origin = NSPoint(x: indent, y: verticalInset)
        container.addSubview(field)
        if let t = toolTip { container.toolTip = t; field.toolTip = t }
        item.view = container
        return item
    }

    // MARK: Lignes du menu

    /// Marge et largeur utile : toutes les colonnes se calent dessus, dans tous les modes.
    private let menuInset: CGFloat = 16
    private let menuWidth: CGFloat = 270

    private func small(_ s: String, color: NSColor = UI.secondary, weight: NSFont.Weight = .regular) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: weight), .foregroundColor: color])
    }

    /// Texte à gauche, valeur calée au bord droit du menu, quelle que soit l'indentation.
    private func rightAligned(_ left: NSAttributedString, _ right: NSAttributedString?, indent: CGFloat = 16) -> NSAttributedString {
        let s = NSMutableAttributedString(attributedString: left)
        if let right = right { s.append(NSAttributedString(string: "\t")); s.append(right) }
        let para = NSMutableParagraphStyle()
        para.tabStops = [NSTextTab(textAlignment: .right, location: menuWidth - (indent - menuInset))]
        para.lineBreakMode = .byTruncatingMiddle
        s.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: s.length))
        return s
    }

    /// Barre arrondie (portion pleine = ce qu'il RESTE), avec un repère vertical à la part
    /// de TEMPS restante. Dessinée à la demande : suit l'apparence claire ou sombre.
    private func barAttachment(_ w: QuotaWindow, width: CGFloat = 112) -> NSAttributedString {
        let remaining = w.limit.remaining, marker = w.timeLeft
        let image = NSImage(size: NSSize(width: width, height: 12), flipped: false) { rect in
            let x = marker.map { ($0 / 100 * Double(width - 2)).rounded() }
            NSGraphicsContext.saveGraphicsState()
            if let x = x {   // jour autour du repère : il se détache du vert comme du gris
                let clip = NSBezierPath(rect: rect)
                clip.append(NSBezierPath(rect: NSRect(x: x - 1.5, y: 0, width: 5, height: 12)))
                clip.windingRule = .evenOdd
                clip.addClip()
            }
            func capsule(_ w: CGFloat) { NSBezierPath(roundedRect: NSRect(x: 0, y: 3, width: w, height: 6), xRadius: 3, yRadius: 3).fill() }
            NSColor.labelColor.withAlphaComponent(0.16).setFill()
            capsule(width)
            if remaining > 0.5 {
                UI.color(forRemaining: remaining).setFill()
                capsule(max(6, CGFloat(remaining / 100) * width))
            }
            NSGraphicsContext.restoreGraphicsState()
            if let x = x {
                NSColor.labelColor.setFill()
                NSRect(x: x, y: 0, width: 2, height: 12).fill()
            }
            return true
        }
        image.accessibilityDescription = UI.pct(remaining)
        let att = NSTextAttachment()
        att.image = image
        att.bounds = CGRect(x: 0, y: -2, width: width, height: 12)
        return NSAttributedString(attachment: att)
    }

    /// Nom du forfait dans une pastille grise.
    private func badge(_ text: String) -> NSAttributedString {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.labelColor]
        let label = NSAttributedString(string: text, attributes: attributes)
        let size = NSSize(width: ceil(label.size().width) + 12, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.labelColor.withAlphaComponent(0.13).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
            label.draw(at: NSPoint(x: 6, y: 1.5))
            return true
        }
        image.accessibilityDescription = text
        let att = NSTextAttachment()
        att.image = image
        att.bounds = CGRect(x: 0, y: -3.5, width: size.width, height: size.height)
        return NSAttributedString(attachment: att)
    }

    /// En-tête d'une section : logo, nom, forfait et âge du relevé à gauche ; coût du jour à droite.
    private func providerHeader(_ name: String, icon: String, plan: String? = nil, note: String? = nil,
                                value: String?, toolTip: String? = nil) -> NSMenuItem {
        let space = NSAttributedString(string: "  ", attributes: [.font: NSFont.systemFont(ofSize: 11)])
        let s = NSMutableAttributedString(attributedString: ProviderIcons.attachment(icon, appearance: NSApp.effectiveAppearance))
        s.append(space)
        s.append(NSAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor]))
        if let plan = plan { s.append(space); s.append(badge(plan.prefix(1).uppercased() + plan.dropFirst())) }
        if let note = note { s.append(space); s.append(small(note)) }
        return displayItem(rightAligned(s, value.map {
            NSAttributedString(string: $0, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor])
        }), indent: menuInset, toolTip: toolTip)
    }

    private typealias Split = Breakdown.Split

    /// Ventilation du coût par type de token, en infobulle (tous les postes).
    private func costTooltip(_ rows: [Split]?, provider: String, total: Double?) -> String? {
        guard let rows = rows, let total = total else { return nil }
        let head = I18n.t("\(provider) cost today: \(UI.humanCost(total, decimals: 2)) (API equivalent, by token type)",
                          "Coût \(provider) du jour : \(UI.humanCost(total, decimals: 2)) (équivalent API, par type)")
        return rows.reduce(head) { acc, r in
            acc + "\n  \(UI.humanCost(r.dollars, decimals: 2))  \(r.label)  (\(UI.humanTokens(r.tokens)))"
        }
    }

    /// La même en lignes de menu (option des Réglages), sans les postes sous 1 %.
    private func tokenBreakdownItems(_ rows: [Split]?) -> [NSMenuItem] {
        guard TokenBreakdownPref.enabled else { return [] }
        return Breakdown.main(rows).map { r in
            let s = NSMutableAttributedString(attributedString: small(r.label))
            s.append(small("  " + UI.humanTokens(r.tokens)))
            return displayItem(rightAligned(s, small(UI.humanCost(r.dollars, decimals: 2)), indent: 36), indent: 36)
        }
    }

    /// Une fenêtre de quota : libellé, barre, % restant et temps avant le reset. Dessous,
    /// l'heure où le quota sera vide si le rythme continue, et en mode normal l'heure de reset.
    private func quotaItems(_ w: QuotaWindow, toolTip: String? = nil) -> [NSMenuItem] {
        let para = NSMutableParagraphStyle()
        para.tabStops = [NSTextTab(textAlignment: .left, location: 50),
                         NSTextTab(textAlignment: .right, location: 212),
                         NSTextTab(textAlignment: .right, location: menuWidth)]
        let s = NSMutableAttributedString(string: w.label + "\t", attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: UI.secondary])
        s.append(barAttachment(w))
        s.append(NSAttributedString(string: "\t" + UI.pct(w.limit.remaining), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: UI.textColor(forRemaining: w.limit.remaining)]))
        if let left = w.limit.resetsAt?.timeIntervalSinceNow, left > 0 { s.append(small("\t" + UI.elapsed(left))) }
        s.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: s.length))
        var tip = [toolTip, w.limit.resetsAt.map { UI.resetText($0) }].compactMap { $0 }
        if w.timeLeft != nil {
            tip.append(I18n.t("The mark shows the time left: a bar shorter than the mark means you are using it too fast.",
                              "Le repère marque le temps restant : une barre plus courte que lui, c'est une consommation trop rapide."))
        }
        var out = [displayItem(s, indent: menuInset, toolTip: tip.isEmpty ? nil : tip.joined(separator: "\n"))]
        if let empty = w.emptyAt {
            out.append(displayItem(small(UI.paceText(empty), color: UI.warning, weight: .medium), indent: menuInset + 50))
        }
        if DetailedMenuStyle.current != .compact, let reset = w.limit.resetsAt {
            out.append(displayItem(small(UI.resetText(reset)), indent: menuInset + 50))
        }
        return out
    }

    /// OpenRouter : solde du compte, toutes clés confondues.
    private func balanceItem(_ r: ProviderReading) -> NSMenuItem? {
        guard let balance = r.balance, let total = r.totalCredits else { return nil }
        let text = I18n.t("Balance: ", "Solde : ") + UI.humanCost(balance, decimals: 2) + " / " + UI.humanCost(total, decimals: 2)
            + " · " + I18n.t("spent ", "dépensé ") + UI.humanCost(total - balance, decimals: 2)
        return displayItem(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 11), .foregroundColor: UI.secondary]), indent: 16,
            toolTip: I18n.t("Whole account; today's spend is in the header", "Compte entier ; la dépense du jour est dans l'en-tête"))
    }

    /// Alibaba : quota gratuit du modèle le plus entamé (tous dans l'infobulle) + consommation sur 24 h.
    private func freeQuotaItems(_ r: ProviderReading) -> [NSMenuItem] {
        let quotas = r.freeQuotas ?? []
        func note(_ s: String, indent: CGFloat = 16, toolTip: String? = nil) -> NSMenuItem {
            displayItem(NSAttributedString(string: s, attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: UI.secondary]), indent: indent, toolTip: toolTip)
        }
        func used(_ q: FreeQuota) -> String {
            "\(q.model) · \(UI.humanTokens(q.total - q.remaining)) / \(UI.humanTokens(q.total)) " + I18n.t("used", "consommés")
        }
        var items: [NSMenuItem] = []
        for w in r.plan ?? [] {
            items += quotaItems(QuotaWindow(label: w.label, limit: Limit(utilization: w.used, resetsAt: w.resetsAt)),
                                toolTip: I18n.t("Token Plan: ", "Token Plan : ") + String(format: "%.2f", w.used) + "% " + I18n.t("used", "consommés"))
        }
        if let q = quotas.first {
            let tip = quotas.map { used($0) + ($0.expires.map { I18n.t(" · expires ", " · expire le ") + $0 } ?? "") }
            items += quotaItems(QuotaWindow(label: I18n.t("free", "gratuit"),
                                            limit: Limit(utilization: 100 - q.remaining / q.total * 100, resetsAt: nil)),
                                toolTip: tip.joined(separator: "\n"))
            items.append(note(used(q), indent: menuInset + 50))
        } else {
            items.append(note(r.remaining == nil ? I18n.t("No active free quota (pay-as-you-go)", "Aucun quota gratuit actif (paiement à l'usage)")
                                                 : I18n.t("Free quota untouched", "Quota gratuit intact")))
        }
        if let tokens = r.tokens24h {
            let calls = r.calls24h.map { " · \(Int($0)) " + I18n.t("calls", "appels") } ?? ""
            let dollars = r.cost24h.map { " · ≤ " + UI.humanCost($0, decimals: 2) } ?? ""
            let tip = r.cost24h.map { _ in
                I18n.t("At full (peak) price, free quota included; billed: ≤ ", "Au tarif plein (heures pleines), quota gratuit compris ; facturé : ≤ ")
                    + UI.humanCost(r.dailyCost ?? 0, decimals: 2)
            }
            items.append(note(I18n.t("24 h: ", "24 h : ") + UI.humanTokens(tokens) + " tokens" + calls + dollars, toolTip: tip))
        }
        return items
    }

    /// En tête du menu : dépense du jour (Claude + Codex) et projection à minuit.
    private func totalItem(_ total: Double?) -> NSMenuItem {
        guard let total = total else {
            return displayItem(NSAttributedString(string: "Agent Usage", attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor]), indent: menuInset)
        }
        func grey(_ s: String) -> NSAttributedString {
            NSAttributedString(string: s, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular), .foregroundColor: UI.secondary])
        }
        let s = NSMutableAttributedString(string: UI.humanCost(total), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 22, weight: .semibold), .foregroundColor: NSColor.labelColor])
        s.append(grey(I18n.t("  today", "  aujourd’hui")))
        let projected = UI.projectedCost(spentSoFar: total).map { UI.humanCost($0) }
        return displayItem(rightAligned(s, projected.map { grey(I18n.t("≈ \($0) by midnight", "≈ \($0) à minuit")) }), indent: menuInset,
                           toolTip: I18n.t("Claude + Codex, at API prices. Projection at today's pace.",
                                           "Claude + Codex, au tarif de l'API. Projection au rythme du jour."))
    }

    private func footerItems() -> [NSMenuItem] {
        func action(_ title: String, _ selector: Selector, _ key: String, note: String? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            item.target = self
            if let note = note {
                let s = NSMutableAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
                s.append(small("   " + note))
                item.attributedTitle = s
            }
            return item
        }
        var note = lastUpdate.map { UI.agoText($0) }
        if let next = nextAllowedFetch, next > Date() {
            let mins = max(1, Int(next.timeIntervalSinceNow / 60))
            note = [note, I18n.t("retry in \(mins) min", "réessai dans \(mins) min")].compactMap { $0 }.joined(separator: " · ")
        }
        return [action(I18n.t("Refresh", "Rafraîchir"), #selector(forceRefresh), "r", note: note),
                action(I18n.t("Settings…", "Réglages…"), #selector(openPreferences), ","),
                action(I18n.t("Quit", "Quitter"), #selector(quit), "q")]
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openPreferences()
        return true
    }

    private var preferencesWindow: NSWindow?
    private var preferencesSettingsScroll: NSScrollView?
    fileprivate var preferencesTab = PrefTab.general
    fileprivate var preferencesSidebar: NSTableView?
    private var preferencesDetail: NSView?
    private var previewMenuSize: (width: NSLayoutConstraint, height: NSLayoutConstraint)?
    private var desktopBarPreview: NSTextField?
    private var detailedPreviewScroll: NSScrollView?
    private var preferencesPreviewTimer: Timer?

    private func updateDetailedMenuPreview() {
        guard preferencesWindow?.isVisible == true, let scroll = detailedPreviewScroll else { return }
        // Les jauges locales utilisent les mêmes closures que les lignes du vrai menu.
        for row in liveRows { row.field.attributedStringValue = row.render() }
        let offset = scroll.contentView.bounds.origin
        let document = MenuPreviewDocument(items: menu.items)
        scroll.documentView = document
        // Le menu simulé prend la largeur du vrai menu : jamais de défilement horizontal.
        let scroller = NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        previewMenuSize?.width.constant = document.frame.width + scroller
        previewMenuSize?.height.constant = document.frame.height + 8
        scroll.contentView.scroll(to: NSPoint(x: offset.x,
            y: min(offset.y, max(0, document.frame.height - scroll.contentSize.height))))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func updatePreferencesPreview() {
        guard let button = statusItem.button else { return }
        for preview in [desktopBarPreview].compactMap({ $0 }) {
            let rendered = NSMutableAttributedString(attributedString: button.attributedTitle)
            // Les symboles de la vraie barre peuvent être blancs sur un fond sombre.
            // Les résout pour l'apparence du bureau simulé, sans modifier les originaux.
            rendered.enumerateAttribute(.attachment, in: NSRange(location: 0, length: rendered.length)) { value, range, _ in
                guard let original = value as? NSTextAttachment, let source = original.image else { return }
                let image = NSImage(size: source.size)
                preview.effectiveAppearance.performAsCurrentDrawingAppearance {
                    image.lockFocus()
                    let rect = NSRect(origin: .zero, size: source.size)
                    source.draw(in: rect)
                    NSColor.labelColor.setFill()
                    rect.fill(using: .sourceIn)
                    image.unlockFocus()
                }
                let attachment = NSTextAttachment()
                attachment.image = image; attachment.bounds = original.bounds
                rendered.addAttribute(.attachment, value: attachment, range: range)
            }
            preview.attributedStringValue = rendered
            preview.alignment = .center
        }
    }

    @objc private func openPreferences() {
        if let window = preferencesWindow, window.isVisible {
            NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil); return
        }
        buildPreferences()
    }

    private func buildPreferences() {
        let isNewWindow = preferencesWindow == nil
        let wasVisible = preferencesWindow?.isVisible == true
        let settingsOffset = preferencesSettingsScroll?.contentView.bounds.origin ?? .zero
        let previewOffset = detailedPreviewScroll?.contentView.bounds.origin ?? .zero
        preferencesPreviewTimer?.invalidate()
        // Réutilise la fenêtre : traduire les réglages ne doit pas la fermer/rouvrir.
        let window = preferencesWindow ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        // En-tête d'app Mac : barre latérale pleine hauteur, titre + sous-titre de la section dans la barre d'outils.
        window.title = PrefTab.title(preferencesTab)
        window.subtitle = PrefTab.subtitle(preferencesTab)
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 940, height: 540)
        if preferencesDetail == nil {
            let toolbar = NSToolbar(identifier: "preferences")
            toolbar.delegate = self; toolbar.displayMode = .iconOnly; toolbar.allowsUserCustomization = false
            window.toolbar = toolbar
            window.toolbarStyle = .unified
            let split = NSSplitViewController()
            let table = NSTableView()
            table.style = .sourceList; table.headerView = nil; table.rowSizeStyle = .default
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("tab"))
            column.resizingMask = .autoresizingMask
            table.addTableColumn(column)
            table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
            table.rowHeight = 28
            table.dataSource = self; table.delegate = self
            preferencesSidebar = table
            let tableScroll = NSScrollView()
            tableScroll.documentView = table; tableScroll.drawsBackground = false; tableScroll.hasVerticalScroller = false
            let sidebarVC = NSViewController(); sidebarVC.view = tableScroll
            let sidebar = NSSplitViewItem(sidebarWithViewController: sidebarVC)
            sidebar.canCollapse = false; sidebar.minimumThickness = 190; sidebar.maximumThickness = 260
            let detailVC = NSViewController(); detailVC.view = NSView()
            split.addSplitViewItem(sidebar)
            split.addSplitViewItem(NSSplitViewItem(viewController: detailVC))
            window.contentViewController = split
            window.setContentSize(NSSize(width: 1080, height: 660))
            preferencesDetail = detailVC.view
        }
        preferencesSidebar?.reloadData()
        if let row = PrefTab.all.firstIndex(of: preferencesTab) { preferencesSidebar?.selectRowIndexes([row], byExtendingSelection: false) }
        preferencesWindow = window
        let configs = AddedProviders.configs
        let content = NSView()

        func text(_ s: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
            let f = NSTextField(labelWithString: s)
            f.font = .systemFont(ofSize: size, weight: weight); f.textColor = color
            f.lineBreakMode = .byTruncatingTail
            f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return f
        }
        func vstack(_ views: [NSView], spacing: CGFloat, inset: CGFloat = 0) -> NSStackView {
            let s = NSStackView(views: views)
            s.orientation = .vertical; s.alignment = .leading; s.spacing = spacing
            s.edgeInsets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
            for v in views { v.widthAnchor.constraint(equalTo: s.widthAnchor, constant: -2 * inset).isActive = true }
            return s
        }
        func pad(_ view: NSView, h: CGFloat, v: CGFloat) -> NSView {
            let s = NSStackView(views: [view])
            s.orientation = .vertical; s.alignment = .leading
            s.edgeInsets = NSEdgeInsets(top: v, left: h, bottom: v, right: h)
            view.widthAnchor.constraint(equalTo: s.widthAnchor, constant: -2 * h).isActive = true
            return s
        }
        // Groupe façon Réglages Système : titre au-dessus, lignes séparées par un filet, note en dessous.
        func group(_ title: String?, footer: String? = nil, _ rows: [NSView]) -> NSView {
            var lines: [NSView] = []
            for (i, r) in rows.enumerated() {
                if i > 0 { let sep = NSBox(); sep.boxType = .separator; lines.append(pad(sep, h: 10, v: 0)) }
                r.heightAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
                lines.append(pad(r, h: 10, v: 7))
            }
            let stack = vstack(lines, spacing: 0)
            let box = PrefCard()
            stack.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 3), stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -3),
                stack.leadingAnchor.constraint(equalTo: box.leadingAnchor), stack.trailingAnchor.constraint(equalTo: box.trailingAnchor)])
            var parts: [NSView] = (title.map { [pad(text($0, weight: .bold), h: 2, v: 0)] } ?? []) + [box]
            if let footer = footer { parts.append(pad(text(footer, size: 11, color: .secondaryLabelColor), h: 2, v: 0)) }
            return vstack(parts, spacing: 6)
        }
        /// Logo, nom, et une ligne d'état en dessous.
        func providerLabel(_ title: String, id: String, status: (text: String, alert: Bool)) -> NSView {
            let icon = NSImageView(image: ProviderIcons.image(id, size: 20, appearance: window.effectiveAppearance) ?? NSImage())
            icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
            let detail = text(status.text, size: 11, color: status.alert ? UI.warning : .secondaryLabelColor)
            detail.toolTip = status.text
            let labels = NSStackView(views: [text(title, weight: .medium), detail])
            labels.orientation = .vertical; labels.alignment = .leading; labels.spacing = 1
            let s = NSStackView(views: [icon, labels])
            s.orientation = .horizontal; s.alignment = .centerY; s.spacing = 10
            s.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)   // c'est elle qui s'étire, pas l'interrupteur
            return s
        }
        func row(_ label: NSView, _ control: NSView, width: CGFloat? = nil) -> NSView {
            label.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            control.setContentHuggingPriority(.required, for: .horizontal)
            if let width = width { control.widthAnchor.constraint(equalToConstant: width).isActive = true }
            let s = NSStackView(views: [label, control])
            s.orientation = .horizontal; s.alignment = .centerY; s.spacing = 12; s.distribution = .fill
            return s
        }
        func toggle(_ title: String, id: String, on: Bool, action: Selector) -> PrefSwitch {
            let sw = PrefSwitch()
            sw.setAccessibilityLabel(title)
            sw.state = on ? .on : .off
            sw.identifier = NSUserInterfaceItemIdentifier(id)
            sw.target = self; sw.action = action
            return sw
        }
        func section(_ title: String, id: String) -> NSView {
            row(providerLabel(title, id: id, status: sectionStatus(id)),
                toggle(title, id: id, on: ContentPref.visible(id), action: #selector(preferenceVisibilityChanged(_:))))
        }

        func glass(_ material: NSVisualEffectView.Material, radius: CGFloat = 0) -> NSVisualEffectView {
            let view = NSVisualEffectView()
            view.material = material; view.blendingMode = .withinWindow; view.state = .active
            view.wantsLayer = true; view.layer?.cornerRadius = radius; view.layer?.masksToBounds = true
            return view
        }
        func macMenuBar(_ indicator: NSTextField, compact: Bool) -> NSView {
            let bar = glass(.headerView)
            let spacer = NSView()
            spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            func menuText(_ value: String, bold: Bool = false) -> NSTextField {
                let label = text(value)
                let font = NSFont.menuBarFont(ofSize: 0)
                label.font = bold ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) : font
                return label
            }
            var items: [NSView] = [menuText(""), menuText("Finder", bold: true)]
            if !compact {
                items += [menuText(I18n.t("File", "Fichier")), menuText(I18n.t("Edit", "Édition"))]
            }
            let wifi = NSImageView(image: NSImage(systemSymbolName: "wifi", accessibilityDescription: nil) ?? NSImage())
            wifi.widthAnchor.constraint(equalToConstant: 14).isActive = true
            wifi.heightAnchor.constraint(equalToConstant: 14).isActive = true
            let clock = DateFormatter(); clock.dateFormat = "HH:mm"
            indicator.setContentHuggingPriority(.required, for: .horizontal)
            indicator.setContentCompressionResistancePriority(.required, for: .horizontal)
            items += [spacer, wifi, indicator, menuText(clock.string(from: Date()))]
            let stack = NSStackView(views: items)
            stack.orientation = .horizontal; stack.alignment = .centerY; stack.spacing = compact ? 10 : 12
            stack.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(stack)
            NSLayoutConstraint.activate([
                bar.heightAnchor.constraint(equalToConstant: 30),
                stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
                stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
                stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor)])
            return bar
        }
        func dock() -> NSView {
            let dock = glass(.hudWindow, radius: 10)
            let paths = ["/System/Library/CoreServices/Finder.app", "/System/Applications/Notes.app",
                         "/System/Applications/System Settings.app", "/System/Applications/Utilities/Terminal.app"]
            let icons: [NSView] = paths.map { path in
                let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: path))
                icon.imageScaling = .scaleProportionallyUpOrDown
                icon.widthAnchor.constraint(equalToConstant: 26).isActive = true
                icon.heightAnchor.constraint(equalToConstant: 26).isActive = true
                return icon
            }
            let stack = NSStackView(views: icons)
            stack.spacing = 8; stack.translatesAutoresizingMaskIntoConstraints = false
            dock.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: dock.leadingAnchor, constant: 8),
                stack.trailingAnchor.constraint(equalTo: dock.trailingAnchor, constant: -8),
                stack.topAnchor.constraint(equalTo: dock.topAnchor, constant: 6),
                stack.bottomAnchor.constraint(equalTo: dock.bottomAnchor, constant: -6)])
            return dock
        }

        // Général
        // Ordre : fournisseurs intégrés, puis personnalisés, puis le cumul à part.
        let popup = NSPopUpButton()
        func header(_ title: String) {
            if #available(macOS 14, *) { popup.menu?.addItem(.sectionHeader(title: title)) }
            else { popup.menu?.addItem(.separator()) }
        }
        for p in BarProvider.allCases where p != .total {
            popup.addItem(withTitle: p.menuTitle); popup.lastItem?.representedObject = p.rawValue
            popup.lastItem?.image = ProviderIcons.image(p.rawValue, appearance: window.effectiveAppearance)
        }
        if !configs.isEmpty { header(I18n.t("Custom", "Personnalisés")) }
        for p in configs {
            popup.addItem(withTitle: p.name); popup.lastItem?.representedObject = "custom:" + p.id
            popup.lastItem?.image = ProviderIcons.image(p.iconID, appearance: window.effectiveAppearance)
        }
        header(I18n.t("All providers", "Tous fournisseurs"))
        popup.addItem(withTitle: BarProvider.total.menuTitle); popup.lastItem?.representedObject = BarProvider.total.rawValue
        popup.lastItem?.image = NSImage(systemSymbolName: "sum", accessibilityDescription: nil)
        let selected = UserDefaults.standard.string(forKey: "customBarProvider").map { "custom:" + $0 } ?? BarPref.current.rawValue
        if let item = popup.itemArray.first(where: { ($0.representedObject as? String) == selected }) { popup.select(item) }
        popup.target = self; popup.action = #selector(preferenceBarChanged(_:))
        let style = NSPopUpButton()
        for mode in DetailedMenuStyle.allCases {
            style.addItem(withTitle: mode.title); style.lastItem?.representedObject = mode.rawValue
        }
        style.selectItem(at: DetailedMenuStyle.allCases.firstIndex(of: DetailedMenuStyle.current) ?? 0)
        style.target = self; style.action = #selector(preferenceMenuStyleChanged(_:))
        let langPopup = NSPopUpButton()
        for l in Lang.allCases {
            langPopup.addItem(withTitle: l.menuTitle); langPopup.lastItem?.representedObject = l.rawValue
        }
        langPopup.selectItem(withTitle: I18n.current.menuTitle)
        langPopup.target = self; langPopup.action = #selector(preferenceLanguageChanged(_:))
        let barGroup = group(I18n.t("Menu bar", "Barre de menus"), [
            row(text(I18n.t("Indicator", "Indicateur")), popup, width: 200)])
        let menuGroup = group(I18n.t("Menu", "Menu"), [
            row(text(I18n.t("Layout", "Présentation")), style, width: 200),
            row(text(I18n.t("Language", "Langue")), langPopup, width: 200),
            row(text(I18n.t("Cost by token type", "Coût par type de token")),
                toggle(I18n.t("Cost by token type", "Coût par type de token"), id: "tokens",
                       on: TokenBreakdownPref.enabled, action: #selector(preferenceTokensChanged(_:))))])

        // Fournisseurs (intégrés puis ajoutés) ; les autres sections du menu à part.
        var providerRows = [section("Claude", id: "claude"), section("Codex", id: "codex"), section("Ollama Cloud", id: "ollama")]
        providerRows += configs.map { p in
            let name = providerLabel(p.name, id: p.iconID, status: addedStatus(p))
            name.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            let more = NSPopUpButton(frame: .zero, pullsDown: true)
            more.isBordered = false
            (more.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
            more.addItem(withTitle: "")
            more.lastItem?.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: I18n.t("Actions", "Actions"))
            for (title, action) in [(I18n.t("Edit…", "Modifier…"), #selector(editProvider(_:))),
                                    (I18n.t("Remove…", "Supprimer…"), #selector(removeProvider(_:)))]
                where !(p.isAlibaba && action == #selector(editProvider(_:))) {
                more.addItem(withTitle: title)
                more.lastItem?.target = self; more.lastItem?.action = action; more.lastItem?.representedObject = p.id
            }
            var views: [NSView] = [name]
            if p.isAlibaba {
                let connect = NSButton(title: alibabaLoginTitle, target: self, action: #selector(connectAlibaba))
                connect.isEnabled = alibabaLogin == nil && Alibaba.binary() != nil
                views.append(connect)
            }
            views += [more, toggle(I18n.t("Show \(p.name)", "Afficher \(p.name)"), id: p.id, on: ContentPref.visible(p.id),
                                   action: #selector(preferenceVisibilityChanged(_:)))]
            let s = NSStackView(views: views)
            s.orientation = .horizontal; s.alignment = .centerY; s.spacing = 8
            return s
        }
        let providersGroup = group(nil,
                                   footer: I18n.t("Turned-off providers are neither shown nor queried.", "Un fournisseur désactivé n'est ni affiché ni interrogé."),
                                   providerRows)
        let otherGroup = group(I18n.t("Other menu sections", "Autres sections du menu"), [
            section(I18n.t("Local models", "Modèles locaux"), id: "local"),
            section(I18n.t("Model switches", "Bascules de modèles"), id: "switches")])
        window.toolbar?.items.first { $0.itemIdentifier == PrefTab.add }?.title = I18n.t("Add a provider…", "Ajouter un fournisseur…")

        let cards = vstack(preferencesTab == PrefTab.providers ? [providersGroup, otherGroup] : [barGroup, menuGroup], spacing: 22)
        let document = FlippedView()
        cards.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(cards)
        let scroll = NSScrollView()
        preferencesSettingsScroll = scroll
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: clip.topAnchor), document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            cards.topAnchor.constraint(equalTo: document.topAnchor, constant: 20), cards.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -20),
            cards.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24), cards.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -12)])

        // Aperçu : un bureau miniature, le menu déroulé sous l'indicateur, à sa taille réelle.
        let previewTitle = text(I18n.t("Preview", "Aperçu"), weight: .bold)
        let detailScroll = NSScrollView()
        detailScroll.hasVerticalScroller = true
        detailScroll.hasHorizontalScroller = false
        detailScroll.autohidesScrollers = true
        detailScroll.drawsBackground = false
        detailedPreviewScroll = detailScroll
        let desktop = MacDesktopPreview()
        let desktopIndicator = text("")
        desktopBarPreview = desktopIndicator
        let desktopMenuBar = macMenuBar(desktopIndicator, compact: true)
        let menuSurface = glass(.menu, radius: 8)
        let simulatedDock = dock()
        for v in [desktopMenuBar, menuSurface, simulatedDock] {
            v.translatesAutoresizingMaskIntoConstraints = false; desktop.addSubview(v)
        }
        detailScroll.translatesAutoresizingMaskIntoConstraints = false
        menuSurface.addSubview(detailScroll)
        updatePreferencesPreview()
        for v in [scroll, previewTitle, desktop] { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
        let menuWidth = menuSurface.widthAnchor.constraint(equalToConstant: 260)
        let menuHeight = menuSurface.heightAnchor.constraint(equalToConstant: 300)
        menuHeight.priority = .defaultHigh
        previewMenuSize = (menuWidth, menuHeight)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor), scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: desktop.leadingAnchor, constant: -12),
            previewTitle.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor, constant: 20),
            previewTitle.leadingAnchor.constraint(equalTo: desktop.leadingAnchor, constant: 2),
            desktop.topAnchor.constraint(equalTo: previewTitle.bottomAnchor, constant: 6),
            desktop.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            desktop.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            desktop.widthAnchor.constraint(equalTo: menuSurface.widthAnchor, constant: 40),
            desktop.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
            desktopMenuBar.topAnchor.constraint(equalTo: desktop.topAnchor),
            desktopMenuBar.leadingAnchor.constraint(equalTo: desktop.leadingAnchor),
            desktopMenuBar.trailingAnchor.constraint(equalTo: desktop.trailingAnchor),
            menuWidth, menuHeight,
            menuSurface.topAnchor.constraint(equalTo: desktopMenuBar.bottomAnchor, constant: 4),
            menuSurface.trailingAnchor.constraint(equalTo: desktop.trailingAnchor, constant: -20),
            menuSurface.bottomAnchor.constraint(lessThanOrEqualTo: simulatedDock.topAnchor, constant: -12),
            detailScroll.topAnchor.constraint(equalTo: menuSurface.topAnchor, constant: 4),
            detailScroll.bottomAnchor.constraint(equalTo: menuSurface.bottomAnchor, constant: -4),
            detailScroll.leadingAnchor.constraint(equalTo: menuSurface.leadingAnchor),
            detailScroll.trailingAnchor.constraint(equalTo: menuSurface.trailingAnchor),
            simulatedDock.centerXAnchor.constraint(equalTo: desktop.centerXAnchor),
            simulatedDock.bottomAnchor.constraint(equalTo: desktop.bottomAnchor, constant: -10)])

        // Remplace le contenu terminé en une fois, sans exposer une page vide.
        if let detail = preferencesDetail {
            detail.subviews.forEach { $0.removeFromSuperview() }
            content.translatesAutoresizingMaskIntoConstraints = false
            detail.addSubview(content)
            NSLayoutConstraint.activate([
                content.topAnchor.constraint(equalTo: detail.topAnchor), content.bottomAnchor.constraint(equalTo: detail.bottomAnchor),
                content.leadingAnchor.constraint(equalTo: detail.leadingAnchor), content.trailingAnchor.constraint(equalTo: detail.trailingAnchor)])
        }
        if isNewWindow { window.center() }
        if !wasVisible {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        content.layoutSubtreeIfNeeded()
        rebuildMenu(usage: lastUsage ?? Usage())
        updateDetailedMenuPreview()
        for (scroller, offset) in [(scroll, settingsOffset), (detailScroll, previewOffset)] {
            let height = scroller.documentView?.frame.height ?? 0
            scroller.contentView.scroll(to: NSPoint(x: offset.x,
                y: min(offset.y, max(0, height - scroller.contentSize.height))))
            scroller.reflectScrolledClipView(scroller.contentView)
        }
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] timer in
            guard let self = self, self.preferencesWindow?.isVisible == true else { timer.invalidate(); return }
            self.refreshLocal()
            self.updateDetailedMenuPreview()
        }
        preferencesPreviewTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// La ligne d'état d'une section, dans les Réglages : (texte, alerte ?).
    private func sectionStatus(_ id: String) -> (text: String, alert: Bool) {
        let u = lastUsage ?? Usage()
        func left(_ plan: String?, _ windows: [QuotaWindow], none: String) -> (String, Bool) {
            // La fenêtre la plus longue : c'est elle qui décide si la semaine tient.
            let quota = windows.first { $0.length == QuotaWindow.week } ?? windows.last
            let parts = [plan?.capitalized, quota.map {
                let left = UI.pct($0.limit.remaining)
                return $0.length == QuotaWindow.week ? I18n.t("\(left) left this week", "reste \(left) cette semaine")
                    : I18n.t("\(left) left (\($0.label))", "reste \(left) (\($0.label))")
            }].compactMap { $0 }
            return (parts.isEmpty ? none : parts.joined(separator: ", "), false)
        }
        switch id {
        case "claude":
            if let notice = claudeNotice { return (notice, true) }
            return left(u.claudePlan, u.claudeWindows, none: I18n.t("No data yet", "Pas encore de données"))
        case "codex":
            return left(u.codexPlan, u.codexWindows, none: I18n.t("No session on this Mac", "Aucune session sur ce Mac"))
        case "ollama":
            if let problem = u.ollamaAlert ?? u.ollamaError { return (problem, true) }
            return left(u.ollamaPlan, u.ollamaWindows,
                        none: I18n.t("Quotas not published; shown when a limit is hit", "Quotas non publiés ; affiché si une limite est atteinte"))
        case "local": return (I18n.t("Ollama and LM Studio on this Mac", "Ollama et LM Studio sur ce Mac"), false)
        default: return (I18n.t("Automatic moves from one model to another", "Passages automatiques d'un modèle à un autre"), false)
        }
    }

    private func addedStatus(_ p: AddedProvider) -> (text: String, alert: Bool) {
        guard ContentPref.visible(p.id), let r = AddedProviders.readings.first(where: { $0.id == p.id }) else {
            return (p.openRouter ? I18n.t("Balance and today's spend", "Solde et dépense du jour")
                    : p.isAlibaba ? I18n.t("Plan and free quota", "Forfait et quota gratuit")
                    : p.url, false)
        }
        if let problem = providerStatus(r) { return (problem, true) }
        let parts = r.windows.prefix(1).map { I18n.t("\(UI.pct($0.limit.remaining)) left", "reste \(UI.pct($0.limit.remaining))") }
            + [r.balance.map { I18n.t("balance ", "solde ") + UI.humanCost($0, decimals: 2) },
               r.dailyCost.map { UI.humanCost($0, decimals: 2) + I18n.t(" today", " aujourd’hui") }].compactMap { $0 }
        let line = parts.joined(separator: ", ")
        return (line.isEmpty ? I18n.t("Connected", "Connecté") : line.prefix(1).uppercased() + line.dropFirst(), false)
    }

    @objc private func preferenceMenuStyleChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String else { return }
        UserDefaults.standard.set(raw, forKey: "detailedMenuStyle")
        publishPreferences()
    }
    @objc private func preferenceLanguageChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String, let l = Lang(rawValue: raw) else { return }
        I18n.set(l)
        publishPreferences()
    }

    private func publishPreferences() {
        let u = lastUsage ?? Usage()
        updateTitle(u)
        rebuildMenu(usage: u)
        WidgetFeed.publish(u, updated: lastUpdate ?? Date())
        if preferencesWindow?.isVisible == true { buildPreferences() }
    }
    @objc private func preferenceVisibilityChanged(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        ContentPref.setVisible(id, sender.state == .on)
        if sender.state == .on { refreshAddedProviders(force: true); refreshLocal() }   // rien n'était relevé, masqué
        publishPreferences()
    }
    @objc private func preferenceTokensChanged(_ sender: NSButton) {
        TokenBreakdownPref.set(sender.state == .on); publishPreferences()
    }
    @objc private func preferenceBarChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String else { return }
        if raw.hasPrefix("custom:") {
            UserDefaults.standard.set(String(raw.dropFirst(7)), forKey: "customBarProvider")
            refreshAddedProviders(force: true)
        } else if let p = BarProvider(rawValue: raw) {
            UserDefaults.standard.removeObject(forKey: "customBarProvider")
            BarPref.set(p)
        }
        publishPreferences()
    }

    private var addedRefreshAt: Date?
    private var addedGeneration = 0
    private var alibabaLogin: Process?
    private var alibabaLoginTitle: String {
        alibabaLogin == nil ? I18n.t("Sign in…", "Se connecter…") : I18n.t("Signing in…", "Connexion en cours…")
    }

    private func alibabaLoginItem() -> NSMenuItem {
        let item = NSMenuItem(title: alibabaLoginTitle, action: #selector(connectAlibaba), keyEquivalent: "")
        item.target = self
        item.identifier = NSUserInterfaceItemIdentifier("alibaba-login")
        item.isEnabled = alibabaLogin == nil && Alibaba.binary() != nil
        item.toolTip = I18n.t("Open Alibaba sign-in in your browser", "Ouvrir la connexion Alibaba dans le navigateur")
        return item
    }

    private func providerStatus(_ r: ProviderReading) -> String? {
        guard let error = r.error else { return nil }
        return Alibaba.requiresLogin(error) ? Alibaba.signInRequired : error
    }

    private func providerErrorItems(_ r: ProviderReading) -> [NSMenuItem] {
        guard let status = providerStatus(r) else { return [] }
        var items = [displayItem(NSAttributedString(string: status, attributes: [
            .font: NSFont.systemFont(ofSize: 11), .foregroundColor: UI.warning]),
            indent: menuInset, toolTip: r.error, wrapWidth: menuWidth)]
        if AddedProviders.configs.contains(where: { $0.id == r.id && $0.isAlibaba }) {
            items.append(alibabaLoginItem())
        }
        return items
    }

    @objc private func connectAlibaba() {
        guard alibabaLogin == nil, let bin = Alibaba.binary() else { return }
        let proc = Alibaba.loginProcess(bin)
        alibabaLogin = proc
        proc.terminationHandler = { [weak self] process in
            DispatchQueue.main.async {
                guard let self, self.alibabaLogin === process else { return }
                self.alibabaLogin = nil
                self.refreshAddedProviders(force: true)
                self.rebuildMenu(usage: self.lastUsage ?? Usage())
                if self.preferencesWindow?.isVisible == true { self.buildPreferences() }
                if process.terminationStatus != 0 {
                    self.providerMessage(I18n.t("Alibaba sign-in did not finish. Try again from Sign in…",
                        "La connexion Alibaba n’a pas abouti. Réessaie avec Se connecter…"))
                }
            }
        }
        do {
            try proc.run()
            rebuildMenu(usage: lastUsage ?? Usage())
            if preferencesWindow?.isVisible == true { buildPreferences() }
        } catch {
            alibabaLogin = nil
            providerMessage(I18n.t("Could not start Alibaba sign-in. Check that bailian-cli is installed.",
                "Impossible de lancer la connexion Alibaba. Vérifie l’installation de bailian-cli."))
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        alibabaLogin?.terminationHandler = nil
        if alibabaLogin?.isRunning == true { alibabaLogin?.terminate() }
    }

    private func refreshAddedProviders(force: Bool) {
        if !force, let date = addedRefreshAt, Date().timeIntervalSince(date) < 300 { return }
        addedRefreshAt = Date()
        addedGeneration += 1
        let generation = addedGeneration
        let inBar = UserDefaults.standard.string(forKey: "customBarProvider")
        let configs = AddedProviders.configs.filter { ContentPref.visible($0.id) || $0.id == inBar }
        let ids = Set(AddedProviders.configs.map { $0.id })
        AddedProviders.readings.removeAll { !ids.contains($0.id) }
        for p in configs {
            DispatchQueue.global(qos: .utility).async {
                let reading = AddedProviders.read(p)
                DispatchQueue.main.async {
                    guard self.addedGeneration == generation else { return }
                    AddedProviders.readings.removeAll { $0.id == p.id }
                    AddedProviders.readings.append(reading)
                    AddedProviders.readings.sort { a, b in
                        (configs.firstIndex { $0.id == a.id } ?? 0) < (configs.firstIndex { $0.id == b.id } ?? 0)
                    }
                    let usage = self.lastUsage ?? Usage()
                    if self.preferencesWindow?.isVisible == true { self.buildPreferences() }
                    self.updateTitle(usage)
                    WidgetFeed.publish(usage, updated: self.lastUpdate ?? Date())
                    if self.menuOpen { self.pendingLocalRebuild = true }
                    else { self.rebuildMenu(usage: usage) }
                }
            }
        }
    }

    private func providerMessage(_ text: String) {
        let alert = NSAlert()
        alert.messageText = I18n.t("Provider settings", "Configuration du fournisseur")
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private var pickedDetected: Int?

    @objc private func addProvider() {
        let found = AddedProviders.detect()
        let alert = NSAlert()
        alert.messageText = I18n.t("Add a provider", "Ajouter un fournisseur")
        alert.informativeText = found.isEmpty
            ? I18n.t("No provider found in OpenCode, Codex or the environment.", "Aucun fournisseur trouvé dans OpenCode, Codex ou l'environnement.")
            : I18n.t("Found in your AI tools (OpenCode, Codex, environment).", "Trouvés dans tes outils IA (OpenCode, Codex, environnement).")
        alert.addButton(withTitle: I18n.t("Custom API…", "API personnalisée…"))
        alert.addButton(withTitle: I18n.t("Cancel", "Annuler"))
        let rows: [NSView] = found.enumerated().map { index, d in
            let icon = NSImageView()
            switch d.kind {
            case .builtIn(let section): icon.image = ProviderIcons.image(section.lowercased(), appearance: alert.window.effectiveAppearance)
            case .openRouter: icon.image = ProviderIcons.image("openrouter", appearance: alert.window.effectiveAppearance)
            case .alibaba: icon.image = ProviderIcons.image("alibaba", appearance: alert.window.effectiveAppearance)
            case .added: icon.image = ProviderIcons.image(d.name.lowercased(), appearance: alert.window.effectiveAppearance)
            case .custom: break
            }
            if icon.image == nil { icon.image = NSImage(systemSymbolName: "server.rack", accessibilityDescription: nil) }
            icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
            let name = NSTextField(labelWithString: d.name)
            name.font = .systemFont(ofSize: 13, weight: .medium); name.lineBreakMode = .byTruncatingTail
            let detail = NSTextField(labelWithString: d.source)
            detail.font = .systemFont(ofSize: 11); detail.textColor = .secondaryLabelColor
            let labels = NSStackView(views: [name, detail]); labels.orientation = .vertical; labels.alignment = .leading; labels.spacing = 1
            labels.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let trailing: NSView
            func status(_ s: String) -> NSView {
                let f = NSTextField(labelWithString: s); f.font = .systemFont(ofSize: 11); f.textColor = .secondaryLabelColor; return f
            }
            func button(_ title: String) -> NSView {
                let b = NSButton(title: title, target: self, action: #selector(detectedProviderPicked(_:)))
                b.bezelStyle = .rounded; b.controlSize = .small; b.tag = index
                return b
            }
            switch d.kind {
            case .builtIn(let section): trailing = status(I18n.t("Tracked: \(section)", "Suivi : \(section)"))
            case .added: trailing = status(I18n.t("Already added", "Déjà ajouté"))
            case .openRouter(let hasKey): trailing = button(hasKey ? I18n.t("Add", "Ajouter") : I18n.t("Set Up…", "Configurer…"))
            case .alibaba: trailing = button(I18n.t("Add", "Ajouter"))
            case .custom: trailing = button(I18n.t("Set Up…", "Configurer…"))
            }
            let spacer = NSView()
            spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            let row = NSStackView(views: [icon, labels, spacer, trailing])
            row.orientation = .horizontal; row.alignment = .centerY; row.spacing = 8
            return row
        }
        if !rows.isEmpty {
            let list = NSStackView(views: rows)
            list.orientation = .vertical; list.alignment = .leading; list.spacing = 8
            for r in rows { r.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true }
            list.widthAnchor.constraint(equalToConstant: 360).isActive = true
            list.layoutSubtreeIfNeeded()
            list.frame = NSRect(origin: .zero, size: NSSize(width: 360, height: list.fittingSize.height))
            alert.accessoryView = list
        }
        pickedDetected = nil
        NSApp.activate(ignoringOtherApps: true)
        let answer = alert.runModal()
        if answer == .alertFirstButtonReturn { showProviderEditor(nil, openRouter: false); return }
        guard let index = pickedDetected, found.indices.contains(index) else { return }
        let d = found[index]
        if case .openRouter(let hasKey) = d.kind {
            if hasKey, AddedProviders.importOpenRouter() == nil {
                refreshAddedProviders(force: true)
                if preferencesWindow?.isVisible == true { buildPreferences() }
            } else { showProviderEditor(nil, openRouter: true) }
        } else if case .alibaba = d.kind {
            // Pas de clé ni d'URL : `bl` porte la session ; une erreur guide l'installation ou la connexion.
            AddedProviders.save(AddedProviders.configs + [AddedProvider(name: "Alibaba", url: "", openRouter: false, alibaba: true)])
            refreshAddedProviders(force: true)
            if preferencesWindow?.isVisible == true { buildPreferences() }
        } else {
            showProviderEditor(nil, openRouter: false, name: d.name)
        }
    }

    @objc private func detectedProviderPicked(_ sender: NSButton) {
        pickedDetected = sender.tag
        NSApp.stopModal(withCode: NSApplication.ModalResponse(rawValue: 2000))
    }

    @objc private func editProvider(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let p = AddedProviders.configs.first(where: { $0.id == id }) else { return }
        showProviderEditor(p, openRouter: p.openRouter)
    }

    @objc private func removeProvider(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let p = AddedProviders.configs.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = I18n.t("Remove \(p.name)?", "Supprimer \(p.name) ?")
        alert.informativeText = I18n.t("Its saved API key will also be deleted from Keychain.", "Sa clé API sera également supprimée du Trousseau.")
        alert.addButton(withTitle: I18n.t("Cancel", "Annuler"))
        alert.addButton(withTitle: I18n.t("Remove", "Supprimer"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        let status = AddedProviders.storeKey(nil, id: id)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            providerMessage(I18n.t("Cannot delete Keychain item (\(status)).", "Impossible de supprimer la clé du Trousseau (\(status)).")); return
        }
        AddedProviders.save(AddedProviders.configs.filter { $0.id != id })
        ContentPref.setVisible(id, true)
        if UserDefaults.standard.string(forKey: "customBarProvider") == id { UserDefaults.standard.removeObject(forKey: "customBarProvider") }
        if preferencesWindow?.isVisible == true { buildPreferences() }
        AddedProviders.readings.removeAll { $0.id == id }
        refreshAddedProviders(force: true)
        let usage = lastUsage ?? Usage()
        rebuildMenu(usage: usage)
        WidgetFeed.publish(usage, updated: lastUpdate ?? Date())
    }

    private func showProviderEditor(_ existing: AddedProvider?, openRouter: Bool, name prefill: String = "") {
        let alert = NSAlert()
        alert.messageText = existing == nil ? I18n.t("Add provider", "Ajouter un fournisseur") : I18n.t("Edit provider", "Modifier le fournisseur")
        alert.informativeText = openRouter
            ? I18n.t("Paste a standard OpenRouter API key. Shows daily spend and the key's remaining budget (if capped), not account balance.", "Colle une clé API OpenRouter standard. Affiche la dépense du jour et le budget restant de la clé (si plafonnée), pas le solde du compte.")
            : I18n.t("GET JSON over HTTPS • Authorization: Bearer <key>. Enter at least one numeric field path: remaining quota 0–100% or daily cost in USD. A chat/completions URL is not a usage endpoint.", "GET JSON en HTTPS • Authorization: Bearer <clé>. Renseigne au moins un chemin numérique : quota restant 0–100 % ou coût du jour en USD. Une URL de chat/completions n'est pas un endpoint de consommation.")
        alert.addButton(withTitle: I18n.t("Save & test", "Enregistrer et tester"))
        alert.addButton(withTitle: I18n.t("Cancel", "Annuler"))
        let height: CGFloat = openRouter ? 174 : 278
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 430, height: height))
        var y = height
        func field(_ label: String, value: String, placeholder: String = "", secure: Bool = false) -> NSTextField {
            y -= 21
            let text = NSTextField(labelWithString: label)
            text.font = NSFont.systemFont(ofSize: 11)
            text.frame = NSRect(x: 0, y: y, width: 430, height: 18)
            view.addSubview(text)
            y -= 29
            let input: NSTextField = secure ? NSSecureTextField() : NSTextField()
            input.frame = NSRect(x: 0, y: y, width: 430, height: 24)
            input.stringValue = value; input.placeholderString = placeholder
            view.addSubview(input)
            y -= 2
            return input
        }
        let name = field(I18n.t("Name", "Nom"), value: existing?.name ?? (openRouter ? "OpenRouter" : prefill))
        let url = field(I18n.t("Usage API URL", "URL de l'API de consommation"), value: existing?.url ?? (openRouter ? "https://openrouter.ai/api/v1/key" : ""), placeholder: "https://…/usage")
        if openRouter { url.isEditable = false; url.isSelectable = true }
        let key = field(I18n.t("API key (stored in Keychain)", "Clé API (conservée dans le Trousseau)"), value: "", placeholder: existing == nil ? "sk-…" : I18n.t("Leave empty to keep the current key", "Laisser vide pour conserver la clé"), secure: true)
        var remaining: NSTextField?
        var cost: NSTextField?
        if !openRouter {
            remaining = field(I18n.t("JSON path: remaining % (optional)", "Chemin JSON : % restant (facultatif)"), value: existing?.remainingPath ?? "", placeholder: "data.remaining_percent")
            cost = field(I18n.t("JSON path: daily cost USD (optional)", "Chemin JSON : coût du jour USD (facultatif)"), value: existing?.dailyCostPath ?? "", placeholder: "data.usage_daily")
        }
        alert.accessoryView = view
        alert.window.initialFirstResponder = existing == nil && !openRouter ? name : key
        NSApp.activate(ignoringOtherApps: true)
        // Garder les champs remplis en cas d'erreur de validation ou de Trousseau.
        while alert.runModal() == .alertFirstButtonReturn {
            func clean(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
            var p = existing ?? AddedProvider(name: "", url: "", openRouter: openRouter)
            p.name = clean(name.stringValue); p.url = clean(url.stringValue)
            p.remainingPath = clean(remaining?.stringValue ?? "")
            p.dailyCostPath = clean(cost?.stringValue ?? "")
            let secret = clean(key.stringValue)
            let others = AddedProviders.configs.filter { $0.id != p.id }
            if p.name.isEmpty || p.name.count > 32 || p.name.contains(where: { $0.isNewline }) {
                providerMessage(I18n.t("Enter a name of 1–32 characters.", "Renseigne un nom de 1 à 32 caractères.")); continue
            }
            if (["Claude", "Codex", "Ollama"] + others.map { $0.name }).contains(where: { $0.lowercased() == p.name.lowercased() }) {
                providerMessage(I18n.t("This name is already in use.", "Ce nom est déjà utilisé.")); continue
            }
            guard AddedProviders.validURL(p.url, openRouter: openRouter) != nil else {
                providerMessage(I18n.t("Use an HTTPS URL without credentials, query or fragment.", "Utilise une URL HTTPS sans identifiants, paramètres ni fragment.")); continue
            }
            if !openRouter && p.remainingPath.isEmpty && p.dailyCostPath.isEmpty {
                providerMessage(I18n.t("Enter at least one JSON field path.", "Renseigne au moins un chemin de champ JSON.")); continue
            }
            if secret.isEmpty && (existing == nil || existing?.url != p.url) {
                providerMessage(I18n.t("Enter the API key. Re-enter it when changing the destination URL.", "Renseigne la clé API. Saisis-la à nouveau si tu changes l'URL de destination.")); continue
            }
            if secret.contains(where: { $0.isWhitespace || $0.isNewline }) {
                providerMessage(I18n.t("The key must not contain spaces or line breaks.", "La clé ne doit pas contenir d'espaces ni de retours à la ligne.")); continue
            }
            if !secret.isEmpty {
                let status = AddedProviders.storeKey(secret, id: p.id)
                guard status == errSecSuccess else {
                    providerMessage(I18n.t("Keychain could not save the key (\(status)).", "Le Trousseau n'a pas pu enregistrer la clé (\(status)).")); continue
                }
            }
            AddedProviders.save(others + [p])
            if preferencesWindow?.isVisible == true { buildPreferences() }
            AddedProviders.readings.removeAll { $0.id == p.id }
            AddedProviders.readings.append(ProviderReading(id: p.id, name: p.name, error: I18n.t("Checking connection…", "Test de connexion…")))
            refreshAddedProviders(force: true)
            let usage = lastUsage ?? Usage()
            rebuildMenu(usage: usage)
            WidgetFeed.publish(usage, updated: lastUpdate ?? Date())
            break
        }
    }

    /// Section Claude : forfait et coût du jour, puis les fenêtres que le compte possède
    /// (Ultra n'a pas de limite 5 h).
    private func claudeItems(_ u: Usage) -> [NSMenuItem] {
        let rows = Breakdown.claude(u)
        var items = [providerHeader("Claude", icon: "claude", plan: u.claudePlan,
                                    value: u.todayCost.map { UI.humanCost($0, decimals: 2) },
                                    toolTip: costTooltip(rows, provider: "Claude", total: u.todayCost))]
        for w in u.claudeWindows { items += quotaItems(w) }
        if let notice = claudeNotice {
            items.append(displayItem(small(notice, color: UI.warning), indent: menuInset, wrapWidth: menuWidth))
        }
        return items + tokenBreakdownItems(rows)
    }

    /// Section Codex : forfait, coût, fenêtres disponibles et âge du relevé local.
    private func codexItems(_ u: Usage) -> [NSMenuItem] {
        let rows = Breakdown.codex(u), windows = u.codexWindows
        // Compact : l'âge du relevé n'apparaît que s'il commence à dater.
        let age = u.codexAsOf.flatMap { asOf -> String? in
            guard !windows.isEmpty, DetailedMenuStyle.current != .compact || Date().timeIntervalSince(asOf) > 900 else { return nil }
            return UI.agoText(asOf)
        }
        var items = [providerHeader("Codex", icon: "codex", plan: u.codexPlan, note: age,
                                    value: u.codexTodayCost.map { UI.humanCost($0, decimals: 2) },
                                    toolTip: costTooltip(rows, provider: "Codex", total: u.codexTodayCost))]
        for w in windows { items += quotaItems(w) }
        if windows.isEmpty && u.codexTodayCost == nil {
            items.append(displayItem(small(I18n.t("Codex data unavailable", "Données Codex indisponibles")), indent: menuInset))
        }
        return items + tokenBreakdownItems(rows)
    }

    /// Section Ollama Cloud : affichée UNIQUEMENT si une clé API est configurée
    /// (sinon on n'a rien à montrer). Pas de ligne de reset : l'API n'en publie pas.
    private func ollamaItems(_ u: Usage) -> [NSMenuItem] {
        guard u.ollamaSession != nil || u.ollamaWeekly != nil || u.ollamaError != nil || u.ollamaAlert != nil || u.ollamaSessionInactive == true else { return [] }
        var items: [NSMenuItem] = [providerHeader("Ollama", icon: "ollama", plan: u.ollamaPlan ?? "cloud", value: nil,
            toolTip: I18n.t("Cloud quotas remaining, not local model usage", "Quotas cloud restants, pas la consommation des modèles locaux"))]
        func note(_ text: String) -> NSMenuItem {
            displayItem(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: UI.secondary]), indent: 16)
        }
        if let error = u.ollamaAlert ?? u.ollamaError { items.append(note(error)); return items }
        if u.ollamaSessionInactive == true { items.append(note(I18n.t("Session inactive — no requests in this window", "Session inactive — aucune requête dans cette fenêtre"))) }
        for w in u.ollamaWindows { items += quotaItems(w) }
        if let date = u.ollamaAsOf {
            items.append(note(I18n.t("Remaining quotas · reading ", "Quotas restants · relevé ") + UI.agoText(date)))
        }
        if (u.ollamaSession != nil && u.ollamaSession?.resetsAt == nil) || (u.ollamaWeekly != nil && u.ollamaWeekly?.resetsAt == nil) {
            items.append(note(I18n.t("Reset time not provided by Ollama", "Heure de reset non fournie par Ollama")))
        }
        // Le coût Ollama porte sur 4 SEMAINES : on l'étiquette explicitement pour qu'il
        // ne se confonde pas avec les coûts du JOUR affichés au-dessus, et on ne
        // l'additionne nulle part.
        if let c = u.ollamaCost4w, c > 0 {
            items.append(displayItem(NSAttributedString(
                string: I18n.t("\(UI.humanCost(c, decimals: 2)) over 4 weeks",
                               "\(UI.humanCost(c, decimals: 2)) sur 4 semaines"),
                attributes: [.font: NSFont.systemFont(ofSize: 10),
                             .foregroundColor: UI.secondary]), indent: 16))
        }
        return items
    }

    /// « Bascules aujourd'hui : N » puis un trajet « from → to » par ligne (×N · heure de la
    /// dernière) avec la raison de la dernière en sous-titre. Vide si aucune bascule du jour.
    private func switchItems(_ u: Usage) -> [NSMenuItem] {
        guard let list = u.llmSwitches, !list.isEmpty else { return [] }
        let hm = DateFormatter()
        hm.locale = I18n.locale
        hm.dateFormat = "HH:mm"
        var items = [providerHeader(I18n.t("Model switches", "Bascules de modèles"), icon: "switches", value: "\(list.count)")]
        for g in LlmSwitches.grouped(list).prefix(6) {
            items.append(displayItem(rightAligned(small(g.route), small("×\(g.count) · \(hm.string(from: g.last.ts))"), indent: 36), indent: 36))
            if !g.last.reason.isEmpty {
                items.append(self.displayItem(NSAttributedString(string: g.last.reason, attributes: [
                    .font: NSFont.systemFont(ofSize: 10),
                    .foregroundColor: UI.secondary]), indent: 52))
            }
        }
        return items
    }

    /// Section « Modèles locaux » (Ollama local + LM Studio). Elle apparaît dès qu'un
    /// runtime répond OU qu'on a compté quelque chose aujourd'hui, et reste absente
    /// sinon — comme Ollama Cloud sans clé. Aucune colonne de dollars : ces modèles
    /// tournent sur la machine, leur consommation se mesure en tokens.
    private func localItems(_ u: Usage) -> [NSMenuItem] {
        let detected = (u.localDetected ?? []).compactMap { LocalRuntime(rawValue: $0) }
        let counted = u.localByRuntime ?? [:]
        let procs = u.localProcs ?? []
        guard !detected.isEmpty || !counted.isEmpty || !procs.isEmpty else { return [] }

        let compact = DetailedMenuStyle.current == .compact
        func attr(_ label: String, _ value: String, size: CGFloat, color: NSColor, indent: CGFloat) -> NSAttributedString {
            func part(_ s: String) -> NSAttributedString {
                NSAttributedString(string: s, attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular), .foregroundColor: color])
            }
            return self.rightAligned(part(label), part(value), indent: indent)
        }

        /// Ligne « libellé … valeur », valeur alignée à droite.
        func row(_ label: String, _ value: String, indent: CGFloat,
                 size: CGFloat, color: NSColor) -> NSMenuItem {
            self.displayItem(attr(label, value, size: size, color: color, indent: indent), indent: indent)
        }

        /// Ligne redessinée chaque seconde menu ouvert ; `value` relit `lastUsage`.
        func liveRow(_ label: String, indent: CGFloat, size: CGFloat, color: NSColor,
                     value: @escaping (Usage) -> String) -> NSMenuItem {
            let render: () -> NSAttributedString = { [weak self] in
                attr(label, (self?.lastUsage).map(value) ?? "", size: size, color: color, indent: indent)
            }
            let item = self.displayItem(attr(label, value(u), size: size, color: color, indent: indent), indent: indent)
            if let f = item.view?.subviews.first as? NSTextField { self.liveRows.append((f, render)) }
            return item
        }

        func note(_ text: String, indent: CGFloat = 16) -> NSMenuItem {
            self.displayItem(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 10),
                .foregroundColor: UI.secondary]), indent: indent)
        }

        // En-tête : total de tokens du jour à droite — là où les autres sections
        // affichent des dollars, pour garder la même colonne de lecture.
        var items = [providerHeader(I18n.t("Local models", "Modèles locaux"), icon: "local",
                                    value: u.localTokens.map { UI.humanTokens($0) + " tokens" }, toolTip: I18n.t(
            "Runs on your Mac: no quota and no bill — so this counts tokens and requests, not dollars.",
            "Tourne sur ton Mac : ni quota ni facture — on compte donc des tokens et des requêtes, pas des dollars."))]

        // Un bloc par runtime, puis le détail par modèle (les plus gros d'abord).
        for rt in LocalRuntime.allCases {
            let models = counted[rt.rawValue] ?? [:]
            let isUp = detected.contains(rt)
            guard isUp || !models.isEmpty else { continue }
            if compact && models.isEmpty { continue }   // « rien de compté » n'apprend rien
            let name = rt.displayName + (isUp ? "" : I18n.t(" · stopped", " · arrêté"))
            let value = models.isEmpty
                ? I18n.t("nothing counted", "rien de compté")
                : "\(models.values.reduce(0) { $0 + $1.requests }) req  ·  "
                  + UI.humanTokens(models.values.reduce(0.0) { $0 + $1.total })
            items.append(row(name, value, indent: 28, size: 11, color: UI.secondary))

            // Un modèle par ligne : chargés d'abord (temps restant avant déchargement),
            // puis ceux comptés aujourd'hui mais déjà sortis de la mémoire.
            let loaded = u.localLoaded?[rt.rawValue] ?? []
            let rest = models.keys.filter { !loaded.contains($0) }
                .sorted { models[$0]!.total > models[$1]!.total }
            for model in (loaded + rest).prefix(6) {
                let isLoaded = loaded.contains(model)
                let key = rt.rawValue
                items.append(liveRow(model, indent: 44, size: 10,
                                     color: UI.secondary) { u in
                    var parts: [String] = []
                    if isLoaded { parts.append(UI.localTTL(u.localExpiry?[key]?[model])) }
                    parts.append((u.localByRuntime?[key]?[model]).map { UI.humanTokens($0.total) + " tok" } ?? "0 tok")
                    return parts.joined(separator: "  ·  ")
                })
            }
        }

        // GPU : occupation globale, puis les modèles qui tournent HORS Ollama / LM Studio
        // (scripts MLX, llama.cpp…), avec leur programme et depuis quand.
        if u.localGPU != nil || !procs.isEmpty {
            items.append(liveRow("GPU", indent: 28, size: 11, color: UI.secondary) { u in
                u.localGPU.map { UI.pct($0) } ?? "—"
            })
            for p in procs {
                items.append(liveRow(p.model, indent: 44, size: 10, color: UI.secondary) { _ in
                    "\(p.engine)  ·  " + UI.elapsed(Date().timeIntervalSince1970 - p.started)
                })
                items.append(note("\(p.program) · pid \(p.pid)", indent: 56))
            }
        }

        // Le compteur démarre automatiquement ; seul le trafic qui le traverse est visible.
        // Compact : ces notes de diagnostic passent dans l'infobulle de l'en-tête.
        let listening = LocalCounter.shared.running
        var hints: [String] = []
        for rt in (detected.isEmpty ? LocalRuntime.allCases : detected) {
            if !listening.contains(rt) {
                hints.append(I18n.t("\(rt.displayName): port \(rt.counterPort) unavailable — not counting",
                                    "\(rt.displayName) : port \(rt.counterPort) indisponible — pas de comptage"))
            } else if (counted[rt.rawValue] ?? [:]).isEmpty {
                hints.append("\(rt.displayName) → \(rt.clientHint)")
            }
        }
        if compact {
            if !hints.isEmpty, let head = items.first?.view {
                head.toolTip = ([head.toolTip ?? ""] + hints).joined(separator: "\n")
            }
            return items
        }
        for hint in hints { items.append(note(hint, indent: 28)) }
        return items
    }
    /// Les résumés utilisent les mêmes quotas que le mode normal : aucune estimation.
    private func summarizedSections(_ u: Usage) -> [NSMenuItem] {
        var result: [NSMenuItem] = []
        func add(_ id: String, _ name: String, cost: Double?, windows: [QuotaWindow],
                 status: String? = nil, details: [NSMenuItem]) {
            guard ContentPref.visible(id), !details.isEmpty else { return }
            let parts = windows.map { $0.label + " " + UI.pct($0.limit.remaining) }
            var title = name + (parts.isEmpty ? "" : "   " + parts.joined(separator: " · "))
            if let status = status { title += "   " + status }
            if let cost = cost { title += "   " + UI.humanCost(cost, decimals: 2) }
            if DetailedMenuStyle.current == .folded {
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                for detail in details { submenu.addItem(detail) }
                item.submenu = submenu
                result.append(item)
            } else {
                let tip = details.compactMap { item in
                    (item.view?.subviews.first as? NSTextField)?.stringValue
                        .replacingOccurrences(of: "\u{FFFC}", with: "").replacingOccurrences(of: "\t", with: "  ")
                        .trimmingCharacters(in: .whitespaces)
                }.joined(separator: "\n")
                result.append(displayItem(NSAttributedString(string: title, attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.labelColor]), indent: 16, toolTip: tip))
            }
        }
        add("claude", "Claude", cost: u.todayCost, windows: u.claudeWindows, details: claudeItems(u))
        add("codex", "Codex", cost: u.codexTodayCost, windows: u.codexWindows, details: codexItems(u))
        add("ollama", "Ollama", cost: nil, windows: u.ollamaWindows,
            status: u.ollamaAlert ?? u.ollamaError ?? (u.ollamaSessionInactive == true ? I18n.t("session inactive", "session inactive") : nil), details: ollamaItems(u))
        for r in AddedProviders.readings {
            let details = addedItems(r), windows = r.error == nil ? r.windows : []
            let status = providerStatus(r).map { Alibaba.requiresLogin($0) ? Alibaba.signInRequired : I18n.t("Unavailable", "Indisponible") }
            add(r.id, r.name, cost: r.dailyCost, windows: windows, status: status, details: details)
            if DetailedMenuStyle.current == .ultra, ContentPref.visible(r.id) {
                for item in details where item.identifier?.rawValue == "alibaba-login" { result.append(item) }
            }
        }
        let local = localItems(u)
        let localStatus = u.localTokens.map { UI.humanTokens($0) + " tokens" } ?? I18n.t("no tokens counted", "aucun token compté")
        add("local", I18n.t("Local models", "Modèles locaux"), cost: nil, windows: [], status: localStatus, details: local)
        add("switches", I18n.t("Model switches", "Bascules de modèles"), cost: nil, windows: [],
            status: u.llmSwitches.map { "\($0.count)" }, details: switchItems(u))
        return result
    }

    /// Un fournisseur ajouté : quotas, solde, ou message d'erreur.
    private func addedItems(_ r: ProviderReading) -> [NSMenuItem] {
        let icon = AddedProviders.configs.first { $0.id == r.id }?.iconID ?? r.id
        var items = [providerHeader(r.name, icon: icon, value: r.dailyCost.map { UI.humanCost($0, decimals: 2) },
            toolTip: I18n.t("Daily API spend; separate from the Claude/Codex total", "Dépense API du jour ; séparée du total Claude/Codex"))]
        if r.error != nil { return items + providerErrorItems(r) }
        if r.freeQuotas != nil {
            items += freeQuotaItems(r)
        } else {
            let requests = r.dailyRequestLimit.map { "\(Int(r.dailyRequestsRemaining ?? 0))/\(Int($0)) " + I18n.t("requests", "requêtes") }
            for w in r.windows { items += quotaItems(w, toolTip: requests) }
        }
        return items + [balanceItem(r)].compactMap { $0 }
    }

    func rebuildMenu(usage: Usage? = nil, loadingMessage: String? = nil) {
        menu.removeAllItems()
        liveRows.removeAll()
        menu.addItem(totalItem(usage?.totalTodayCost))
        menu.addItem(.separator())

        if let msg = loadingMessage {
            menu.addItem(displayItem(NSAttributedString(string: msg, attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: UI.secondary,
            ])))
        } else if let u = usage {
            if DetailedMenuStyle.current == .ultra || DetailedMenuStyle.current == .folded {
                for item in summarizedSections(u) { menu.addItem(item) }
            } else {
            // Deux sections compactes : Claude puis Codex.
            if ContentPref.visible("claude") { for item in claudeItems(u) { menu.addItem(item) } }
            if ContentPref.visible("codex") {
                menu.addItem(.separator())
                for item in codexItems(u) { menu.addItem(item) }
            }
            let ollama = ollamaItems(u)
            if ContentPref.visible("ollama") && !ollama.isEmpty {
                menu.addItem(.separator())
                for item in ollama { menu.addItem(item) }
            }
            for r in AddedProviders.readings where ContentPref.visible(r.id) {
                menu.addItem(.separator())
                for item in addedItems(r) { menu.addItem(item) }
            }
            let local = localItems(u)
            let switches = switchItems(u)
            let showLocal = ContentPref.visible("local") && !local.isEmpty
            let showSwitches = ContentPref.visible("switches") && !switches.isEmpty
            if showLocal || showSwitches {
                menu.addItem(.separator())
                if showLocal { for item in local { menu.addItem(item) } }
                if showLocal && showSwitches { menu.addItem(.separator()) }
                if showSwitches { for item in switches { menu.addItem(item) } }
            }
            }
        }

        menu.addItem(.separator())
        for item in footerItems() { menu.addItem(item) }
        updateDetailedMenuPreview()
    }

    @objc func quit() { NSApplication.shared.terminate(nil) }
}

// MARK: - Point d'entrée

/// Imprime l'usage en texte (mode diagnostic terminal).
func printUsage(_ u: Usage) {
    func quotas(_ windows: [QuotaWindow]) {
        for w in windows {
            let (f, e) = UI.bar(remaining: w.limit.remaining)
            print("\(w.label.padding(toLength: 12, withPad: " ", startingAt: 0)): \(UI.pct(w.limit.remaining)) restant  ["
                  + String(repeating: "#", count: f) + String(repeating: ".", count: e) + "]  " + UI.resetText(w.limit.resetsAt))
            if let empty = w.emptyAt { print("              " + UI.paceText(empty)) }
        }
    }
    func split(_ rows: [Breakdown.Split]?) {
        for r in rows ?? [] {
            let money = UI.humanCost(r.dollars, decimals: 2)
            print("  \(r.label.padding(toLength: 12, withPad: " ", startingAt: 0))"
                  + String(repeating: " ", count: max(0, 8 - money.count)) + "\(money)  (\(UI.humanTokens(r.tokens)))")
        }
    }
    if let total = u.totalTodayCost {
        print("Aujourd'hui  : ≈ \(UI.humanCost(total, decimals: 2)) (coût API équivalent, Claude+Codex)")
        if let proj = UI.projectedCost(spentSoFar: total) {
            print("Projection   : ≈ \(UI.humanCost(proj)) en fin de journée (au rythme actuel)")
        }
    }
    if let t = u.todayTokens {
        print("Tokens (jour): Claude \(UI.humanTokens(t))" +
              (u.codexTodayTokens.map { $0 > 0 ? "  ·  Codex \(UI.humanTokens($0))" : "" } ?? ""))
    }
    // Reflète le mode réellement choisi (menu « Barre de menus »), coût compris.
    func bar(_ windows: [QuotaWindow]) -> String {
        windows.isEmpty ? "—" : windows.map { "\($0.label) \(UI.pct($0.limit.remaining))" }.joined(separator: "  ·  ")
    }
    let (barBody, barCost): (String, Double?) = {
        switch BarPref.current {
        case .claude: return (bar(u.claudeWindows), u.todayCost)
        case .codex:  return (bar(u.codexWindows), u.codexTodayCost)
        case .ollama: return (bar(u.ollamaWindows), nil)
        case .total:  return ("", u.totalTodayCost)
        }
    }()
    // Le « $— » n'a de sens que si la barre ne montre RIEN d'autre (mode cumul sans
    // ccusage) : Ollama n'a pas de coût du jour à afficher.
    let barTail = barCost.map { (barBody.isEmpty ? "" : "  ·  ") + UI.humanCost($0) }
        ?? (barBody.isEmpty ? "$—" : "")
    print("Titre barre  : [\(BarPref.current.menuTitle)] \(barBody)" + barTail)
    print("— Claude" + (u.claudePlan.map { " (plan \($0))" } ?? "") + " —")
    quotas(u.claudeWindows)
    split(Breakdown.claude(u))
    print("— Codex" + (u.codexPlan.map { " (plan \($0))" } ?? "") + " —")
    quotas(u.codexWindows)
    if let asOf = u.codexAsOf { print("Codex relevé: \(UI.agoText(asOf))") }
    if u.ollamaSession != nil || u.ollamaWeekly != nil {
        print("— Ollama Cloud" + (u.ollamaPlan.map { " (plan \($0))" } ?? "") + " —")
        quotas(u.ollamaWindows)
        if let c = u.ollamaCost4w { print("Ollama (4 sem.): \(UI.humanCost(c, decimals: 2))") }
    }
    if u.localDetected != nil || u.localByRuntime != nil {
        let up = (u.localDetected ?? []).compactMap { LocalRuntime(rawValue: $0)?.displayName }
        print("— Modèles locaux —")
        print("Détectés    : " + (up.isEmpty ? "aucun" : up.joined(separator: ", "))
              + "  (comptage automatique)")
        for rt in LocalRuntime.allCases {
            guard let models = u.localByRuntime?[rt.rawValue], !models.isEmpty else { continue }
            let reqs = models.values.reduce(0) { $0 + $1.requests }
            let toks = models.values.reduce(0.0) { $0 + $1.total }
            print("\(rt.displayName.padding(toLength: 12, withPad: " ", startingAt: 0)): \(reqs) req · \(UI.humanTokens(toks)) tokens")
            for (model, use) in models.sorted(by: { $0.value.total > $1.value.total }) {
                print("  \(model.padding(toLength: 26, withPad: " ", startingAt: 0))"
                      + "\(use.requests) req · in \(UI.humanTokens(use.input)) · out \(UI.humanTokens(use.output))")
            }
        }
        if u.localByRuntime == nil {
            print("Compté      : rien aujourd'hui"
                  + " — pointe le client sur " + LocalRuntime.allCases.map { $0.clientHint }.joined(separator: " / "))
        }
    }
    if let cc = u.codexTodayCost, let ct = u.codexTodayTokens {
        print("Codex (jour): \(UI.humanCost(cc, decimals: 2)) · \(UI.humanTokens(ct)) tokens")
        split(Breakdown.codex(u))
    } else if u.codexWindows.isEmpty {
        print("Codex       : données indisponibles")
    }
}

// `--notify-test` : envoie une notification d'exemple et quitte. Sert à vérifier que
// les bannières de reset s'affichent bien (autorisation macOS, attribution au bundle).
if CommandLine.arguments.contains("--notify-test") {
    Notifier.shared.configure()   // pose le délégué + demande l'autorisation
    // Laisse revenir l'autorisation, puis envoie ; on tient la run loop le temps
    // que le centre de notifications délivre la bannière.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
        Notifier.shared.send(title: "✅ Test de notification",
                             body: "Si tu vois cette bannière, les notifs de reset fonctionnent.")
    }
    RunLoop.main.run(until: Date().addingTimeInterval(3))
    print("Notification envoyée — vérifie le coin haut-droit / le centre de notifications.")
    print("Si rien n'apparaît : Réglages Système ▸ Notifications ▸ Agent Usage → autoriser.")
    exit(0)
}

// `--local` : diagnostic des modèles locaux SEULS (aucun appel réseau sortant, pas
// de trousseau). Sonde Ollama et LM Studio, imprime les compteurs du jour et, avec
// `--serve`, tient le compteur ouvert pour qu'on puisse lui envoyer du trafic.
if CommandLine.arguments.contains("--local") {
    var u = Usage()
    Fetcher.readLocal(into: &u)
    for rt in LocalRuntime.allCases {
        let up = (u.localDetected ?? []).contains(rt.rawValue)
        print("\(rt.displayName.padding(toLength: 12, withPad: " ", startingAt: 0)): "
              + (up ? "en ligne sur \(rt.upstreamBase)" : "absent (\(rt.upstreamBase))")
              + "   compteur → \(rt.counterBase)  [\(rt.clientHint)]")
        if let loaded = u.localLoaded?[rt.rawValue], !loaded.isEmpty {
            for m in loaded {
                print("              chargé : \(m)  \(UI.localTTL(u.localExpiry?[rt.rawValue]?[m]))")
            }
        }
    }
    print("GPU         : " + (u.localGPU.map { String(format: "%.0f %%", $0) } ?? "—"))
    for p in u.localProcs ?? [] {
        print("              \(p.model)  [\(p.engine)]  \(p.program) · pid \(p.pid) · depuis \(UI.elapsed(Date().timeIntervalSince1970 - p.started))")
    }
    let sw = LlmSwitches.today()
    print("Bascules du jour : \(sw.count)" + LlmSwitches.grouped(sw).map { "\n  \($0.route) ×\($0.count) (\($0.last.reason))" }.joined())
    let day = LocalUsage.today()
    if day.runtimes.isEmpty {
        print("Compteurs du jour : vides.")
    } else {
        print("Compteurs du jour : \(day.totalRequests) req · \(UI.humanTokens(day.totalTokens)) tokens")
        for (rt, models) in day.runtimes.sorted(by: { $0.key < $1.key }) {
            for (model, use) in models.sorted(by: { $0.value.total > $1.value.total }) {
                print("  \(rt)/\(model) : \(use.requests) req · in \(UI.humanTokens(use.input)) · out \(UI.humanTokens(use.output))")
            }
        }
    }
    if CommandLine.arguments.contains("--serve") {
        LocalCounter.shared.apply(enabled: true)
        let ports = LocalCounter.shared.running.map { "\($0.displayName) \($0.counterBase)" }
        print("Compteur ouvert : " + (ports.isEmpty ? "AUCUN port (déjà pris ?)" : ports.joined(separator: "  ·  ")))
        print("Ctrl-C pour arrêter. Envoie une requête, puis relance `--local` pour voir le total.")
        RunLoop.main.run()
    }
    exit(0)
}

// `--mock` : utilisation factice (pas d'appel réseau) + vraies données ccusage.
// Sert à vérifier le rendu coût/tokens quand l'API est rate-limitée (429).
if CommandLine.arguments.contains("--mock") {
    var u = Usage()
    u.fiveHour = Limit(utilization: 30, resetsAt: Date().addingTimeInterval(2 * 3600))
    u.sevenDay = Limit(utilization: 80, resetsAt: Date().addingTimeInterval(36 * 3600))
    let c = Ccusage.read()
    u.apply(c)
    u.claudePlan = Auth.plan()
    let cl = CodexLimits.read()
    u.codexFiveHour = cl.fiveHour
    u.codexSevenDay = cl.sevenDay
    u.codexPlan = cl.plan
    u.codexAsOf = cl.asOf
    print("[MOCK — utilisation factice 30%/80%, données ccusage + quotas Codex réels]")
    printUsage(u)
    // Vérif du round-trip Codable EN MÉMOIRE (ne pollue pas le vrai cache disque).
    let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
    let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
    if let data = try? enc.encode(CachedUsage(savedAt: Date(), usage: u)),
       let c = try? dec.decode(CachedUsage.self, from: data) {
        print("Cache OK (round-trip Codable) : \(UI.humanCost(c.usage.todayCost ?? 0)) · 5h \(Int(c.usage.fiveHour?.remaining ?? 0))%")
    } else {
        print("Cache : ÉCHEC de round-trip")
    }
    exit(0)
}

// `--refresh` : force un renouvellement du token OAuth (refresh_token → nouvel
// access token) et le réécrit dans le trousseau. Sert à valider que le widget
// est autonome (plus besoin de lancer Claude Code). N'imprime jamais les jetons.
if CommandLine.arguments.contains("--refresh") {
    guard let cred = Auth.readCredential() else {
        print("REFRESH : aucun credential dans le trousseau (item « Claude Code-credentials »).")
        exit(1)
    }
    if let o = cred["claudeAiOauth"] as? [String: Any],
       let exp = (o["expiresAt"] as? NSNumber)?.doubleValue {
        let d = Date(timeIntervalSince1970: exp / 1000)
        print("Avant   : access token expirait \(UI.resetText(d))")
    }
    if Auth.refresh(cred) != nil, let fresh = Auth.readCredential(),
       let o = fresh["claudeAiOauth"] as? [String: Any],
       let exp = (o["expiresAt"] as? NSNumber)?.doubleValue {
        let d = Date(timeIntervalSince1970: exp / 1000)
        print("Après   : OK — token rafraîchi et réécrit. Expire \(UI.resetText(d)).")
        exit(0)
    }
    print("Après   : ÉCHEC du refresh (réseau ? refresh_token invalide ? écriture trousseau refusée ?).")
    exit(1)
}

// Import ciblé sans lancer de fenêtre ni afficher la clé.
if CommandLine.arguments.contains("--import-openrouter") {
    if let error = AddedProviders.importOpenRouter() { print(error); exit(1) }
    print("OpenRouter imported into Keychain.")
    exit(0)
}

enum PrefTab {
    static let general = NSToolbarItem.Identifier("general")
    static let providers = NSToolbarItem.Identifier("providers")
    static let all = [general, providers]
    static func title(_ id: NSToolbarItem.Identifier) -> String {
        id == providers ? I18n.t("Providers", "Fournisseurs") : I18n.t("General", "Général")
    }
    static func subtitle(_ id: NSToolbarItem.Identifier) -> String {
        id == providers ? I18n.t("What appears in the menu", "Ce qui apparaît dans le menu")
                        : I18n.t("Menu bar and detailed menu", "Barre de menus et menu détaillé")
    }
    static func symbol(_ id: NSToolbarItem.Identifier) -> String { id == providers ? "square.stack.3d.up" : "gearshape" }
    static let add = NSToolbarItem.Identifier("addProvider")
}

extension AppDelegate: NSToolbarDelegate, NSTableViewDataSource, NSTableViewDelegate {
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.sidebarTrackingSeparator, .flexibleSpace, PrefTab.add] }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard id == PrefTab.add else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = I18n.t("Add a provider", "Ajouter un fournisseur")
        item.isBordered = true
        item.target = self; item.action = #selector(addProvider)
        return item
    }

    func numberOfRows(in tableView: NSTableView) -> Int { PrefTab.all.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = PrefTab.all[row]
        let cell = NSTableCellView()
        let icon = NSImageView(image: NSImage(systemSymbolName: PrefTab.symbol(id), accessibilityDescription: nil) ?? NSImage())
        let label = NSTextField(labelWithString: PrefTab.title(id))
        cell.imageView = icon; cell.textField = label
        let stack = NSStackView(views: [icon, label])
        stack.spacing = 6; stack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                                     stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let row = preferencesSidebar?.selectedRow, PrefTab.all.indices.contains(row),
              PrefTab.all[row] != preferencesTab else { return }
        preferencesTab = PrefTab.all[row]
        buildPreferences()
    }
}

// `--once` : vrai appel à l'API, imprime le résultat et quitte.
if CommandLine.arguments.contains("--once") {
    // fetch livre son résultat sur la main queue → on fait tourner la run loop.
    Fetcher.fetch { result in
        switch result {
        case .ok(let u): printUsage(u)
        case .partial(let u, let m): printUsage(u); print("Claude : \(m)")
        }
        exit(0)
    }
    RunLoop.main.run()
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory) // pas d'icône dans le Dock
app.run()
