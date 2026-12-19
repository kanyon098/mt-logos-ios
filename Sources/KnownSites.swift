// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import Foundation

/// Curated "known sites" (2026-11-29). iOS gives the app only opaque tokens for apps, so the app can never tell that a
/// token IS Instagram. The person says which site an app belongs to; this list maps it to its web domains. No domain
/// name is ever sent to the server or written to the partner log.
struct KnownSite: Identifiable, Hashable {
    let id: String
    let name: String
    let domains: [String]
    /// Each domain plus its www form (a bare domain may not cover subdomains).
    var hosts: [String] { domains.flatMap { [$0, "www." + $0] } }
}

enum KnownSites {
    static let all: [KnownSite] = [
        KnownSite(id: "instagram", name: "Instagram", domains: ["instagram.com", "ig.me"]),
        KnownSite(id: "facebook", name: "Facebook and Messenger", domains: ["facebook.com", "fb.com", "fb.me", "messenger.com", "m.facebook.com"]),
        KnownSite(id: "tiktok", name: "TikTok", domains: ["tiktok.com"]),
        KnownSite(id: "x", name: "X (Twitter)", domains: ["x.com", "twitter.com"]),
        KnownSite(id: "youtube", name: "YouTube", domains: ["youtube.com", "youtu.be", "m.youtube.com"]),
        KnownSite(id: "snapchat", name: "Snapchat", domains: ["snapchat.com"]),
        KnownSite(id: "reddit", name: "Reddit", domains: ["reddit.com", "redd.it"]),
        KnownSite(id: "pinterest", name: "Pinterest", domains: ["pinterest.com", "pin.it"]),
        KnownSite(id: "linkedin", name: "LinkedIn", domains: ["linkedin.com"]),
        KnownSite(id: "threads", name: "Threads", domains: ["threads.net"]),
        KnownSite(id: "twitch", name: "Twitch", domains: ["twitch.tv"]),
        KnownSite(id: "discord", name: "Discord", domains: ["discord.com", "discord.gg"]),
        KnownSite(id: "tumblr", name: "Tumblr", domains: ["tumblr.com"]),
        KnownSite(id: "whatsapp", name: "WhatsApp", domains: ["whatsapp.com", "web.whatsapp.com"])
    ]
    static func site(_ id: String?) -> KnownSite? { all.first { $0.id == id } }
}