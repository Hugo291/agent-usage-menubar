//  AgentUsageWidget.swift — widget WidgetKit (Centre de notifications / Bureau)
//  ---------------------------------------------------------------------------
//  Ce widget ne va RIEN chercher lui-même : une extension WidgetKit est
//  obligatoirement en bac à sable, donc elle ne peut ni lancer `ccusage`, ni lire
//  le trousseau, ni fouiller `~/.codex`. C'est l'app de barre de menus (non
//  sandboxée) qui reste le moteur : elle écrit un instantané JSON dans le
//  conteneur de CETTE extension, puis demande un rafraîchissement.
//
//  Le conteneur évite d'avoir besoin d'un App Group — lequel exigerait un Team ID
//  Apple (compte développeur payant). Ici l'extension lit son propre conteneur,
//  ce qu'un bac à sable autorise toujours.

import WidgetKit
import SwiftUI

// MARK: - Instantané partagé

/// Ce que l'app de barre de menus sait déjà, filtré selon ses Réglages et traduit.
/// Tout est optionnel : un champ absent ne doit jamais faire échouer le rendu.
struct Snapshot: Codable {
    var updated: Double = 0
    var lang: String?                 // l'extension ne peut pas lire les prefs de l'app
    var totalCost: Double?
    var projectedCost: Double?
    var providers: [ProviderSnapshot]?
    /// Ventilation du coût du jour par type de token (postes d'au moins 1 %).
    var claudeSplit: [SplitRow]?
    var codexSplit: [SplitRow]?
    var isFrench: Bool { lang == "fr" }
}

struct ProviderSnapshot: Codable, Identifiable {
    var id: String
    var icon: String
    var name: String
    var plan: String?
    var cost: Double?
    var asOf: Double?
    var error: String?
    var windows: [WindowSnapshot]

    /// La fenêtre la plus entamée : celle à montrer quand il n'y a place que pour une.
    var tightest: WindowSnapshot? { windows.min { $0.left < $1.left } }
}

struct WindowSnapshot: Codable {
    var label: String
    var remaining: Double
    var reset: Double?
    var length: Double?
    var emptyAt: Double?

    /// Heure de reset passée sans nouvelle de l'app : la fenêtre est repartie à zéro.
    private var expired: Bool { reset.map { $0 <= Date().timeIntervalSince1970 } ?? false }
    var left: Double { expired ? 100 : max(0, min(100, remaining)) }
    /// Part du temps restante (0–1) : le repère sur la barre.
    var timeLeft: Double? {
        guard let r = reset, let l = length, l > 0, !expired else { return nil }
        let t = (r - Date().timeIntervalSince1970) / l
        return t <= 1 ? t : nil
    }
    var empty: Date? {
        guard !expired, let e = emptyAt, e > Date().timeIntervalSince1970 else { return nil }
        return Date(timeIntervalSince1970: e)
    }
}

struct SplitRow: Codable {
    var label: String
    var dollars: Double
    var tokens: Double
}

enum Store {
    /// Dans le bac à sable, `~/Library/Caches` EST déjà le conteneur de l'extension :
    /// c'est le même fichier que celui écrit par l'app, via son chemin absolu.
    static var url: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("usage-snapshot.json")
    }

    static func load() -> Snapshot? {
        guard let u = url, let data = try? Data(contentsOf: u) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }
}

// MARK: - Rendu

func t(_ s: Snapshot, _ en: String, _ fr: String) -> String { s.isFrench ? fr : en }
func locale(_ s: Snapshot) -> Locale { Locale(identifier: s.isFrench ? "fr_FR" : "en_US") }

func humanCost(_ c: Double?, decimals: Int = 0) -> String {
    guard let c = c else { return "—" }
    return "$" + String(format: "%.\(decimals)f", c)
}
/// Sous 10 $, les centimes comptent encore.
func shortCost(_ c: Double) -> String { humanCost(c, decimals: c < 10 ? 2 : 0) }

/// 1 234 567 → « 1 M ». Dupliqué côté extension : elle ne partage pas de code avec
/// l'app (deux binaires distincts), seulement le format de l'instantané.
func humanTokens(_ n: Double, _ s: Snapshot) -> String {
    if n >= 1e9 { return String(format: "%.1f", locale: locale(s), n / 1e9) + t(s, " B", " Md") }
    if n >= 1e6 { return String(format: "%.0f M", n / 1e6) }
    if n >= 1e3 { return String(format: "%.0f k", n / 1e3) }
    return String(format: "%.0f", n)
}

func pct(_ v: Double, _ s: Snapshot) -> String { String(format: "%.0f", v) + t(s, "%", "\u{A0}%") }

/// Teintes de texte lisibles en petit, sur fond clair comme sombre (les mêmes que l'app).
private func dynamic(_ light: Int, _ dark: Int) -> Color {
    Color(nsColor: NSColor(name: nil) { a in
        let v = a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        return NSColor(srgbRed: CGFloat(v >> 16) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    })
}
let warningText = dynamic(0xA84A00, 0xFFB340)
let criticalText = dynamic(0xC4161C, 0xFF6B62)

/// Mêmes seuils que l'app : alerte à 25 % restants, critique à 10 %.
func barColor(_ left: Double) -> Color { left <= 10 ? .red : left <= 25 ? .orange : .green }
func textColor(_ left: Double) -> Color { left <= 10 ? criticalText : left <= 25 ? warningText : .primary }

/// Temps avant le reset : « 4 j 9 h », « 2 h 05 », « 12 min ».
func resetText(_ epoch: Double?, _ s: Snapshot) -> String {
    guard let e = epoch else { return "" }
    let secs = Int(e - Date().timeIntervalSince1970)
    guard secs > 0 else { return "" }
    if secs >= 86_400 { return "\(secs / 86_400) " + t(s, "d", "j") + " \(secs % 86_400 / 3600) h" }
    if secs >= 3600 { return String(format: "%d h %02d", secs / 3600, secs % 3600 / 60) }
    return "\(max(1, secs / 60)) min"
}

/// « À ce rythme : vide jeu. 31 vers 17 h » ; `short` : « vide jeu. vers 17 h ».
func paceText(_ empty: Date, _ s: Snapshot, short: Bool = false) -> String {
    let f = DateFormatter()
    f.locale = locale(s)
    let lead = short ? t(s, "empty ", "vide ") : t(s, "At this pace: empty ", "À ce rythme : vide ")
    if empty.timeIntervalSinceNow < 86_400 {
        f.dateFormat = "HH:mm"
        let day = Calendar.current.isDateInToday(empty) ? "" : t(s, "tomorrow ", "demain ")
        return lead + day + t(s, "at ", "à ") + f.string(from: empty)
    }
    let day = short ? "EEE" : "EEE d"
    f.dateFormat = t(s, day + " 'around' HH:00", day + " 'vers' H 'h'")
    return lead + f.string(from: empty)
}

/// Logo embarqué dans l'extension (monochrome sauf Claude), sinon un symbole système.
struct ProviderIcon: View {
    let id: String
    var size: CGFloat = 14
    var body: some View {
        let file = ["claude": "claude.ico", "codex": "codex.png", "openrouter": "openrouter.png"][id]
        let logo = file.flatMap { f in
            Bundle.main.resourceURL.flatMap { NSImage(contentsOf: $0.appendingPathComponent("ProviderIcons/" + f)) }
        }
        Group {
            if let logo = logo {
                Image(nsImage: logo).renderingMode(id == "claude" ? .original : .template).resizable()
            } else {
                Image(systemName: id == "ollama" || id == "alibaba" ? "cloud" : "network").resizable()
            }
        }
        .aspectRatio(contentMode: .fit)
        .frame(width: size, height: size)
    }
}

/// Portion pleine = ce qu'il reste ; repère vertical = part de temps restante.
struct QuotaBar: View {
    let window: WindowSnapshot
    var body: some View {
        GeometryReader { geo in
            let x = window.timeLeft.map { CGFloat($0) * (geo.size.width - 2) }
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.16)).frame(height: 6)
                if window.left > 0.5 {
                    Capsule().fill(barColor(window.left))
                        .frame(width: max(6, geo.size.width * CGFloat(window.left / 100)), height: 6)
                }
                if let x = x {   // jour autour du repère
                    Rectangle().frame(width: 5, height: 12).offset(x: x - 1.5).blendMode(.destinationOut)
                }
            }
            .frame(height: 12)
            .compositingGroup()
            .overlay(alignment: .leading) {
                if let x = x { Rectangle().fill(.primary).frame(width: 2, height: 12).offset(x: x) }
            }
        }
        .frame(height: 12)
    }
}

/// Une fenêtre : libellé, barre, % restant, temps avant le reset ; rythme en dessous.
struct QuotaRow: View {
    let window: WindowSnapshot
    let snap: Snapshot
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(window.label).font(.system(size: 12)).foregroundStyle(.secondary)
                    .lineLimit(1).frame(width: 42, alignment: .leading)
                QuotaBar(window: window)
                Text(pct(window.left, snap)).font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(textColor(window.left)).lineLimit(1).frame(width: 42, alignment: .trailing)
                Text(resetText(window.reset, snap)).font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary).fixedSize().frame(width: 50, alignment: .trailing)
            }
            if let empty = window.empty {
                Text(paceText(empty, snap)).font(.system(size: 11, weight: .medium))
                    .foregroundStyle(warningText).lineLimit(1).padding(.leading, 50)
            }
        }
    }
}

/// Un fournisseur : en-tête (logo, nom, forfait, coût) puis ses fenêtres.
struct ProviderBlock: View {
    let p: ProviderSnapshot
    let snap: Snapshot
    var allWindows = true

    private var age: String? {
        guard let a = p.asOf else { return nil }
        let min = Int((Date().timeIntervalSince1970 - a) / 60)
        guard min > 15 else { return nil }   // un relevé récent n'a pas besoin de date
        let span = min < 60 ? "\(min) min" : min < 1440 ? "\(min / 60) h" : "\(min / 1440) " + t(snap, "d", "j")
        return t(snap, "\(span) ago", "il y a \(span)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                ProviderIcon(id: p.icon)
                Text(p.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                if let plan = p.plan {
                    Text(plan).font(.system(size: 11, weight: .medium)).lineLimit(1)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(.primary.opacity(0.13), in: RoundedRectangle(cornerRadius: 5))
                }
                if let age = age { Text(age).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1) }
                Spacer(minLength: 4)
                if let c = p.cost { Text(shortCost(c)).font(.system(size: 12, weight: .medium).monospacedDigit()) }
            }
            if let error = p.error {
                Text(error).font(.system(size: 11)).foregroundStyle(warningText).lineLimit(1)
            }
            let shown = allWindows ? p.windows : p.tightest.map { [$0] } ?? []
            ForEach(shown.indices, id: \.self) { QuotaRow(window: shown[$0], snap: snap) }
        }
    }
}

/// Des chiffres sans date passent pour frais même quand l'app est arrêtée.
struct UpdatedText: View {
    let snap: Snapshot
    var body: some View {
        let date = Date(timeIntervalSince1970: snap.updated)
        let f = DateFormatter()
        f.locale = locale(snap)
        f.dateFormat = Calendar.current.isDateInToday(date) ? t(snap, "'at' HH:mm", "'à' HH:mm") : t(snap, "MMM d 'at' HH:mm", "'le' d MMM 'à' HH:mm")
        let stale = Date().timeIntervalSince(date) > 3600
        return Text(t(snap, "Updated ", "Mis à jour ") + f.string(from: date))
            .font(.system(size: 11)).foregroundStyle(stale ? AnyShapeStyle(warningText) : AnyShapeStyle(.secondary)).lineLimit(1)
    }
}

/// « Où part le coût Claude » : une barre empilée et sa légende.
struct SplitBar: View {
    let snap: Snapshot
    let rows: [SplitRow]
    private let colors = [dynamic(0x1F4E8C, 0x3E7CC9), dynamic(0x4C8BD6, 0x7FB2EC), dynamic(0xA9CCF2, 0xC9E0F8), dynamic(0x8A929C, 0x6E7680)]

    var body: some View {
        let total = rows.reduce(0) { $0 + $1.dollars }
        VStack(alignment: .leading, spacing: 7) {
            Text(t(snap, "Where Claude's cost goes", "Où part le coût Claude"))
                .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(rows.indices, id: \.self) { i in
                        Rectangle().fill(colors[i % colors.count])
                            .frame(width: max(2, (geo.size.width - 2 * CGFloat(rows.count - 1)) * CGFloat(rows[i].dollars / total)))
                    }
                }
            }
            .frame(height: 8).clipShape(RoundedRectangle(cornerRadius: 4))
            HStack(spacing: 4) {
                ForEach(rows.indices, id: \.self) { i in
                    if i > 0 { Spacer(minLength: 2) }
                    RoundedRectangle(cornerRadius: 2).fill(colors[i % colors.count]).frame(width: 8, height: 8)
                    Text(rows[i].label).font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(shortCost(rows[i].dollars)).font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
            }
            .lineLimit(1).minimumScaleFactor(0.75)
        }
    }
}

struct WidgetBody: View {
    @Environment(\.widgetFamily) var family
    let snap: Snapshot?

    var body: some View {
        if let s = snap, s.updated > 0 {
            let providers = s.providers ?? []
            switch family {
            case .systemSmall: small(s, providers)
            case .systemLarge: large(s, providers)
            default: medium(s, providers)
            }
        } else {
            VStack(spacing: 4) {
                Image(systemName: "menubar.arrow.up.rectangle")
                    .font(.system(size: 18)).foregroundStyle(.secondary)
                Text("Agent Usage").font(.system(size: 12, weight: .semibold))
                Text("Open the menu-bar app").font(.system(size: 10))
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
    }

    private func today(_ s: Snapshot) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(humanCost(s.totalCost)).font(.system(size: 12, weight: .semibold).monospacedDigit())
            Text(t(s, "today", "aujourd’hui")).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .lineLimit(1)
    }

    /// Un widget NE DÉFILE PAS et rogne ce qui dépasse. `ViewThatFits` prend donc la
    /// première version qui tient : tout, puis sans la ventilation, puis une seule
    /// fenêtre par fournisseur, puis les quatre premiers.
    private func large(_ s: Snapshot, _ providers: [ProviderSnapshot]) -> some View {
        ViewThatFits(in: .vertical) {
            largeColumn(s, providers, split: true)
            largeColumn(s, providers, split: false)
            largeColumn(s, providers, split: false, allWindows: false)
            largeColumn(s, Array(providers.prefix(4)), split: false, allWindows: false)
        }
    }

    private func largeColumn(_ s: Snapshot, _ providers: [ProviderSnapshot], split: Bool, allWindows: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(humanCost(s.totalCost)).font(.system(size: 28, weight: .semibold).monospacedDigit())
                Text(t(s, "today", "aujourd’hui")).font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let p = s.projectedCost {
                    Text(t(s, "≈ \(humanCost(p)) by midnight", "≈ \(humanCost(p)) à minuit")).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            ForEach(providers) { p in
                Spacer(minLength: 7)
                if p.id != providers.first?.id { Divider(); Spacer(minLength: 7) }
                ProviderBlock(p: p, snap: s, allWindows: allWindows)
            }
            if split, let rows = s.claudeSplit, !rows.isEmpty {
                Spacer(minLength: 7); Divider(); Spacer(minLength: 7)
                SplitBar(snap: s, rows: rows)
            }
            Spacer(minLength: 7)
            UpdatedText(snap: s)
        }
    }

    private func medium(_ s: Snapshot, _ providers: [ProviderSnapshot]) -> some View {
        ViewThatFits(in: .vertical) {
            mediumColumn(s, Array(providers.prefix(2)), allWindows: true)
            mediumColumn(s, Array(providers.prefix(2)), allWindows: false)
        }
    }

    private func mediumColumn(_ s: Snapshot, _ providers: [ProviderSnapshot], allWindows: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(providers) { p in
                ProviderBlock(p: p, snap: s, allWindows: allWindows)
                Spacer(minLength: 5)
            }
            if providers.isEmpty { Spacer(minLength: 0) }
            HStack { today(s); Spacer(minLength: 4); UpdatedText(snap: s) }
        }
    }

    /// Le premier fournisseur en grand, les suivants sur une ligne, le coût du jour.
    private func small(_ s: Snapshot, _ providers: [ProviderSnapshot]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let p = providers.first {
                HStack(spacing: 5) {
                    ProviderIcon(id: p.icon)
                    Text(p.name).font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 2)
                    if let plan = p.plan { Text(plan).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary) }
                }
                .lineLimit(1)
                Spacer(minLength: 4)
                if let w = p.tightest {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(pct(w.left, s)).font(.system(size: 28, weight: .semibold).monospacedDigit()).foregroundStyle(textColor(w.left))
                        Text(w.label).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    QuotaBar(window: w).padding(.top, 2)
                    if let empty = w.empty {
                        Text(paceText(empty, s, short: true)).font(.system(size: 11, weight: .medium))
                            .foregroundStyle(warningText).lineLimit(1).minimumScaleFactor(0.8).padding(.top, 4)
                    }
                } else if let error = p.error {
                    Text(error).font(.system(size: 11)).foregroundStyle(warningText).lineLimit(3)
                } else if let c = p.cost {
                    Text(shortCost(c)).font(.system(size: 28, weight: .semibold).monospacedDigit())
                }
                Spacer(minLength: 4)
            }
            ForEach(providers.dropFirst().prefix(1)) { p in
                HStack(spacing: 5) {
                    ProviderIcon(id: p.icon, size: 12)
                    Text(p.name).font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer(minLength: 2)
                    if let w = p.tightest {
                        Text(pct(w.left, s)).font(.system(size: 12, weight: .semibold).monospacedDigit()).foregroundStyle(textColor(w.left))
                    } else if let c = p.cost {
                        Text(shortCost(c)).font(.system(size: 12, weight: .semibold).monospacedDigit())
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 4)
            }
            today(s)
        }
    }
}

// MARK: - Timeline

struct Entry: TimelineEntry {
    let date: Date
    let snap: Snapshot?
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: Date(), snap: nil) }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(Entry(date: Date(), snap: Store.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        // Une seule entrée : c'est l'app de barre de menus qui pousse un
        // rafraîchissement (`WidgetCenter`) dès qu'elle a des chiffres frais. Le
        // `.after` n'est qu'un filet si elle ne tourne plus.
        let entry = Entry(date: Date(), snap: Store.load())
        completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(900))))
    }
}

struct AgentUsageWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "AgentUsageWidget", provider: Provider()) { entry in
            WidgetBody(snap: entry.snap)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Agent Usage")
        .description("Quotas left, pace and today's cost for Claude, Codex and your other providers.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

// MARK: - Variante « détail par type de token »

/// Une ligne de ventilation : libellé + tokens à gauche, dollars à droite, et une
/// barre de proportion qui montre d'un coup d'œil quel poste mange le budget.
struct SplitRowView: View {
    let row: SplitRow
    let share: Double          // 0–1, part du coût du fournisseur
    let compact: Bool
    let snap: Snapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(row.label).font(.system(size: 11)).lineLimit(1)
                if !compact {
                    Text(humanTokens(row.tokens, snap)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 2)
                Text(shortCost(row.dollars)).font(.system(size: 11, weight: .medium).monospacedDigit())
                    .fixedSize()   // jamais tronqué en « $60… » : c'est le libellé qui cède
            }
            GeometryReader { geo in
                Capsule().fill(.tint.opacity(0.65)).frame(width: max(1, geo.size.width * CGFloat(share)), height: 3)
            }
            .frame(height: 3)
        }
    }
}

struct SplitBlock: View {
    let id: String
    let name: String
    let rows: [SplitRow]
    let compact: Bool
    let snap: Snapshot

    var body: some View {
        let total = rows.reduce(0.0) { $0 + $1.dollars }
        VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            HStack(spacing: 5) {
                ProviderIcon(id: id, size: 12)
                Text(name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 4)
                Text(shortCost(total)).font(.system(size: 12, weight: .medium).monospacedDigit()).fixedSize()
            }
            ForEach(rows.indices, id: \.self) { i in
                SplitRowView(row: rows[i], share: total > 0 ? rows[i].dollars / total : 0, compact: compact, snap: snap)
            }
        }
    }
}

struct CostDetailBody: View {
    @Environment(\.widgetFamily) var family
    let snap: Snapshot?

    var body: some View {
        if let s = snap, s.updated > 0, (s.claudeSplit?.isEmpty == false || s.codexSplit?.isEmpty == false) {
            content(s)
        } else {
            VStack(spacing: 4) {
                Image(systemName: "chart.pie").font(.system(size: 18)).foregroundStyle(.secondary)
                Text(t(snap ?? Snapshot(), "No cost data", "Pas de données de coût"))
                    .font(.system(size: 11, weight: .semibold)).multilineTextAlignment(.center)
                Text(t(snap ?? Snapshot(), "ccusage needed", "ccusage requis"))
                    .font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }
    }

    /// Un widget NE DÉFILE PAS : tout ce qui dépasse est rogné, en-têtes compris. La
    /// hauteur disponible commande donc la mise en page — la taille moyenne est large
    /// mais basse, d'où deux colonnes plutôt qu'un empilement.
    @ViewBuilder
    private func content(_ s: Snapshot) -> some View {
        let claude = s.claudeSplit ?? []
        let codex = s.codexSplit ?? []
        switch family {
        case .systemSmall:
            // Trop étroit pour deux fournisseurs : le premier seul, et ses 3 premiers postes.
            VStack(alignment: .leading, spacing: 4) {
                if claude.isEmpty { block("codex", "Codex", Array(codex.prefix(3)), true, s) }
                else { block("claude", "Claude", Array(claude.prefix(3)), true, s) }
                Spacer(minLength: 0)
                footer(s, updated: false)
            }
        case .systemLarge:
            VStack(alignment: .leading, spacing: 14) {
                if !claude.isEmpty { block("claude", "Claude", claude, false, s) }
                if !codex.isEmpty { block("codex", "Codex", codex, false, s) }
                Spacer(minLength: 0)
                footer(s)
            }
        default:   // systemMedium : deux colonnes, sinon ça déborde en hauteur.
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top, spacing: 14) {
                    if !claude.isEmpty { block("claude", "Claude", claude, true, s) }
                    if !codex.isEmpty { block("codex", "Codex", codex, true, s) }
                }
                Spacer(minLength: 0)
                footer(s)
            }
        }
    }

    private func block(_ id: String, _ name: String, _ rows: [SplitRow], _ compact: Bool, _ s: Snapshot) -> some View {
        SplitBlock(id: id, name: name, rows: rows, compact: compact, snap: s)
    }

    private func footer(_ s: Snapshot, updated: Bool = true) -> some View {
        HStack(spacing: 5) {
            Text(humanCost(s.totalCost)).font(.system(size: 12, weight: .semibold).monospacedDigit())
            Text(t(s, "today", "aujourd’hui")).font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            if updated { UpdatedText(snap: s) }
        }
        .lineLimit(1)
    }
}

struct AgentUsageCostWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "AgentUsageCostWidget", provider: Provider()) { entry in
            CostDetailBody(snap: entry.snap)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Agent Usage — Cost detail")
        .description("Today's cost split by token type: cache read, cache write, output, input.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

@main
struct AgentUsageWidgetBundle: WidgetBundle {
    var body: some Widget {
        AgentUsageWidget()
        AgentUsageCostWidget()
    }
}
