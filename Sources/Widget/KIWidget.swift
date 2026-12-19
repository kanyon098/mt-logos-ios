// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import SwiftUI
import WidgetKit

// Key indicator widget (2026-12-03). Draws one key indicator's week as a card: title, "done / goal",
// a green progress bar, and a Mon..Sun row of rounded day boxes (number or check when logged, purple
// ring on today, dark when empty). Mirrors kiWeekHtml() in mtλapp.html.
//
// DATA: read only. The web app posts a snapshot to the "widgetData" bridge (WidgetBridge.swift), which
// stores the JSON string in the App Group under `mtlogos.ki.snapshot`. This widget never writes, never
// touches the network and never changes any user data.
//
// NEVER BLANK: if there is no snapshot yet (fresh install, old data) the widget shows a plain "Open
// Switchback" card with an empty week; if the snapshot is old it is still drawn (the day boxes are
// recomputed from today's date and the stored per-day counts), plus a small "Open app to refresh" note
// once it is more than 3 days old. A snapshot that fails to decode is ignored and the last good one stays.

// MARK: - Model

struct KISnapshot: Codable {
    struct Goal: Codable {
        var id: String
        var label: String
        var target: Double
        var total: Double
        var tick: Bool
        var bad: Bool
        var focus: Bool
        var days: [String: Double]
    }
    var v: Int
    var sent: Double          // ms since 1970
    var today: String
    var week: [String]
    var goals: [Goal]
}

enum KIStore {
    static let suite = "group.com.mtlogos.app"
    static let key = "mtlogos.ki.snapshot"

    static func load() -> KISnapshot? {
        guard let s = UserDefaults(suiteName: suite)?.string(forKey: key),
              let d = s.data(using: .utf8),
              let snap = try? JSONDecoder().decode(KISnapshot.self, from: d),
              !snap.goals.isEmpty else { return nil }
        return snap
    }
}

// MARK: - Week math (same rules as the web app: Monday start, the day rolls at 3 AM)

enum KIWeek {
    static func dayKey(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Monday..Sunday keys of the week containing `now` (3 AM shift like logicalNow()).
    static func keys(now: Date) -> (keys: [String], todayIndex: Int) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let logical = now.addingTimeInterval(-3 * 3600)
        let weekday = cal.component(.weekday, from: logical)            // 1 = Sunday
        let back = weekday == 1 ? 6 : weekday - 2                       // days since Monday
        let startOfDay = cal.startOfDay(for: logical)
        let monday = cal.date(byAdding: .day, value: -back, to: startOfDay) ?? startOfDay
        let keys = (0..<7).map { i -> String in
            dayKey(cal.date(byAdding: .day, value: i, to: monday) ?? monday)
        }
        return (keys, back)
    }
}

// MARK: - View data

struct KIDay: Identifiable {
    let id: Int
    let letter: String
    let value: Double
    let isToday: Bool
    let isFuture: Bool
}

struct KICard {
    var title: String
    var total: Double
    var target: Double
    var tick: Bool
    var bad: Bool
    var days: [KIDay]
    var needsRefresh: Bool
    var placeholder: Bool

    var met: Bool { target > 0 && total >= target }
    var fraction: Double { target > 0 ? min(1, max(0, total / target)) : 0 }

    static let letters = ["MON", "TUE", "WED", "THU", "FRI", "SAT", "SUN"]

    static func build(from snap: KISnapshot?, now: Date) -> KICard {
        let (keys, ti) = KIWeek.keys(now: now)
        guard let snap = snap else {
            return KICard(title: "Open Switchback", total: 0, target: 0, tick: true, bad: false,
                          days: (0..<7).map { KIDay(id: $0, letter: letters[$0], value: 0, isToday: $0 == ti, isFuture: $0 > ti) },
                          needsRefresh: false, placeholder: true)
        }
        // Pick the starred focus KI, else the first one.
        let g = snap.goals.first(where: { $0.focus }) ?? snap.goals[0]
        let days = (0..<7).map { i in
            KIDay(id: i, letter: letters[i], value: g.days[keys[i]] ?? 0, isToday: i == ti, isFuture: i > ti)
        }
        let total = days.reduce(0) { $0 + $1.value }   // recomputed for THIS week, so an old snapshot rolls over correctly
        let ageDays = (now.timeIntervalSince1970 * 1000 - snap.sent) / 86_400_000
        return KICard(title: g.label, total: total, target: g.target, tick: g.tick, bad: g.bad,
                      days: days, needsRefresh: ageDays > 3, placeholder: false)
    }
}

func kiFmt(_ n: Double) -> String {
    let r = (n * 100).rounded() / 100
    return r == r.rounded() ? String(Int(r)) : String(format: "%.2f", r)
}

// MARK: - Colors (from the web app's dark theme)

extension Color {
    static let kiCard = Color(red: 0.106, green: 0.125, blue: 0.157)        // card background
    static let kiBox = Color(red: 0.137, green: 0.176, blue: 0.251)         // empty day box
    static let kiBoxLine = Color(red: 0.47, green: 0.55, blue: 0.80).opacity(0.24)
    static let kiLabel = Color(red: 0.357, green: 0.42, blue: 0.52)         // MON TUE labels
    static let kiText = Color(red: 0.90, green: 0.93, blue: 0.97)
    static let kiMuted = Color(red: 0.62, green: 0.68, blue: 0.78)
    static let kiGreen = Color(red: 0.31, green: 0.78, blue: 0.53)
    static let kiGreenDeep = Color(red: 0.10, green: 0.54, blue: 0.33)
    static let kiLime = Color(red: 0.71, green: 1.0, blue: 0.61)
    static let kiPurple = Color(red: 0.63, green: 0.50, blue: 0.84)
    static let kiRed = Color(red: 0.88, green: 0.35, blue: 0.35)
}

// MARK: - Views

struct KIBar: View {
    let card: KICard
    let height: CGFloat
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.kiBox)
                Capsule().stroke(Color.kiBoxLine, lineWidth: 1)
                if card.fraction > 0 {
                    Capsule()
                        .fill(LinearGradient(
                            colors: card.bad ? [Color.kiRed, Color.kiRed]
                                  : card.met ? [Color.kiGreen, Color.kiLime]
                                  : [Color.kiGreenDeep, Color.kiGreen],
                            startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(height, geo.size.width * card.fraction))
                }
            }
        }
        .frame(height: height)
    }
}

struct KIDayBox: View {
    let day: KIDay
    let card: KICard
    let compact: Bool

    var content: String {
        if day.value <= 0 { return "" }
        if card.tick && day.value <= 1 { return "✓" }
        return kiFmt(day.value)
    }

    var body: some View {
        let on = day.value > 0
        let radius: CGFloat = compact ? 6 : 9
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(on
                      ? AnyShapeStyle(LinearGradient(
                            colors: card.bad ? [Color(red: 0.54, green: 0.10, blue: 0.10), Color.kiRed]
                                             : [Color.kiGreen, Color(red: 0.25, green: 0.62, blue: 0.43)],
                            startPoint: .top, endPoint: .bottom))
                      : AnyShapeStyle(Color.kiBox))
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .stroke(day.isToday ? Color.kiPurple.opacity(0.9) : Color.kiBoxLine, lineWidth: day.isToday ? 2 : 1)
            Text(content)
                .font(.system(size: compact ? 11 : 14, weight: .bold))
                .foregroundColor(Color(red: 0.02, green: 0.09, blue: 0.05))
        }
        .opacity(day.isFuture ? 0.45 : 1)
    }
}

struct KIWidgetView: View {
    let card: KICard
    let family: WidgetFamily

    var countText: some View {
        Group {
            if card.placeholder {
                Text("no data yet").foregroundColor(Color.kiMuted)
            } else if card.target > 0 {
                (Text(kiFmt(card.total)).foregroundColor(card.bad ? Color.kiRed : Color.kiGreen).fontWeight(.heavy)
                 + Text(" / \(kiFmt(card.target))\(card.met ? " ✓" : "")").foregroundColor(Color.kiMuted))
            } else if card.bad {
                (Text(kiFmt(card.total)).foregroundColor(Color.kiRed).fontWeight(.heavy)
                 + Text(" goal: 0").foregroundColor(Color.kiMuted))
            } else {
                Text("no goal yet").foregroundColor(Color.kiMuted)
            }
        }
        .font(.system(size: family == .systemSmall ? 15 : 18, weight: .semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    var small: Bool { family == .systemSmall }

    var body: some View {
        VStack(alignment: .leading, spacing: small ? 6 : 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(card.title)
                    .font(.system(size: small ? 15 : 19, weight: .bold))
                    .foregroundColor(Color.kiText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Spacer(minLength: 4)
                if !small { countText }
            }
            if small { countText }
            KIBar(card: card, height: small ? 9 : 12)
            HStack(spacing: small ? 3 : 6) {
                ForEach(card.days) { d in
                    VStack(spacing: small ? 2 : 4) {
                        if !small {
                            Text(d.letter)
                                .font(.system(size: 9.5, weight: .bold))
                                .tracking(0.6)
                                .foregroundColor(Color.kiLabel)
                        }
                        KIDayBox(day: d, card: card, compact: small)
                            .frame(height: small ? 20 : 34)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            if card.needsRefresh {
                Text("Open Switchback to refresh")
                    .font(.system(size: 9.5))
                    .foregroundColor(Color.kiLabel)
            }
        }
        .padding(.horizontal, small ? 2 : 4)
    }
}

// MARK: - Timeline

struct KIEntry: TimelineEntry {
    let date: Date
    let card: KICard
}

struct KIProvider: TimelineProvider {
    func placeholder(in context: Context) -> KIEntry {
        KIEntry(date: Date(), card: KICard.build(from: nil, now: Date()))
    }

    func getSnapshot(in context: Context, completion: @escaping (KIEntry) -> Void) {
        completion(KIEntry(date: Date(), card: KICard.build(from: KIStore.load(), now: Date())))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<KIEntry>) -> Void) {
        let now = Date()
        let snap = KIStore.load()    // nil only if nothing valid was ever stored: the card then shows the plain prompt
        // Entries: now, and the next two 3 AM rollovers, so the day highlight moves on its own.
        var entries = [KIEntry(date: now, card: KICard.build(from: snap, now: now))]
        var cal = Calendar.current
        cal.timeZone = TimeZone.current
        var next = cal.nextDate(after: now, matching: DateComponents(hour: 3, minute: 1), matchingPolicy: .nextTime) ?? now.addingTimeInterval(3600 * 6)
        for _ in 0..<2 {
            entries.append(KIEntry(date: next, card: KICard.build(from: snap, now: next)))
            next = cal.date(byAdding: .day, value: 1, to: next) ?? next.addingTimeInterval(86_400)
        }
        // Re-read hourly as a backstop; the app also asks for a reload whenever the data changes.
        completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(3600))))
    }
}

struct KIWidgetEntryView: View {
    @Environment(\.widgetFamily) var family
    let entry: KIEntry
    var body: some View {
        KIWidgetView(card: entry.card, family: family)
            .widgetCardBackground()
    }
}

extension View {
    @ViewBuilder func widgetCardBackground() -> some View {
        if #available(iOSApplicationExtension 17.0, *) {
            self.containerBackground(Color.kiCard, for: .widget)
        } else {
            self.padding(12).background(Color.kiCard)
        }
    }
}

struct KeyIndicatorWidget: Widget {
    let kind = "KeyIndicatorWidget"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: KIProvider()) { entry in
            KIWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Key indicator")
        .description("This week's progress on your focus key indicator.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct KIWidgetBundle: WidgetBundle {
    var body: some Widget {
        KeyIndicatorWidget()
    }
}
