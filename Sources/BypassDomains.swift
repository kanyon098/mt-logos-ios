// Copyright (c) 2026 Mt. Logos LLC. All rights reserved.
import Foundation

/// Built-in "bypass" domains (2026-12-07, UNCOMPILED until CI builds it). ONE FILE ON PURPOSE: to add or remove a domain, edit
/// the arrays below, nothing else. These are added to the Screen Time web filter (WebContentSettings.FilterPolicy.auto) when
/// Block adult content is ON, next to the person's own blocked sites, because Apple's adult filter judges a site by its own
/// address and so can miss: search engines with weak or no SafeSearch (image results), web proxies that fetch a page on the
/// person's behalf, copies of pages kept by cache or archive sites, and translate or AMP proxies that re-serve a page from a
/// different address.
///
/// RULES
/// - ORDER IS PRIORITY. If the filter list is full, the person's OWN sites win and this list is cut from the BOTTOM, so keep the
///   most important entries at the top of each group and the groups in the order below.
/// - Apple's cap is 50 domains for the whole filter list (see WebDomainBlocker.appleMax). built-ins + the person's own sites
///   must fit in it; WebDomainBlocker.apply does the counting and records how many were left out so the page can say so.
/// - A domain here is blocked for the whole domain (its sub-addresses too, as far as Apple matches them), so keep to
///   addresses whose main purpose is the bypass. Do not add general sites people use for work or school.
/// - The Switchback DNS filter keeps its own server-side list (worker/gen-blocklist.js); this one is only for Screen Time.
enum BypassDomains {
    /// Build 81 (2026-12-12), Kanyon's split of Apple's 50-domain list: the main Screen Time list holds the 35 HIGHEST-RISK entries below
    /// (these are first in `builtIn`) and the person keeps 15 slots for their own sites. If they have fewer than 15 own sites, the unused
    /// slots are filled with the next entries of `rest` (never left empty). Entries that do not fit go to the best-effort overflow store
    /// (WebDomainBlocker.apply), so no built-in is ever dropped from the list. ORDER IS RANK: edit it here, nothing else.
    /// Apple matches a domain and its sub-addresses, so yandex.az covers mail., images., passport. and sso.passport. under it.
    static let primary35: [String] = [
        // Yandex (its image search is the known loophole): main names first, then each country site, then its own short names
        "yandex.com", "yandex.ru", "ya.ru", "yandex.net", "yandex.com.tr", "yandex.kz", "yandex.by", "yandex.co", "yandex.us",
        "yandex.uz", "yandex.ua", "yandex.az", "yandex.co.il", "yandex.com.ge", "yandex.md", "yandex.tj", "nic.yandex",
        "dzen.ru", "turbopages.org", "xn--d1acpjx3f.xn--p1ai",
        // Other search engines with weak or no SafeSearch
        "baidu.com", "sogou.com",
        // Web proxies whose job is to open a page for you
        "croxyproxy.com", "croxyproxy.rocks", "proxysite.com", "kproxy.com", "4everproxy.com", "proxyium.com", "hide.me",
        "blockaway.net", "filterbypass.me",
        // Archive and cache copies of pages
        "archive.ph", "archive.today", "archive.is", "webcache.googleusercontent.com",
    ]
    /// Next in rank: fills the unused own-site slots first, then the overflow store.
    static let rest: [String] = [
        "hidemyass.com", "whoer.net", "vpnbook.com",                      // more proxies and unblockers
        "yastatic.net", "yastat.net", "yadi.sk", "ya.cc",                  // Yandex static, disk and short-link hosts
        "web.archive.org", "cachedview.nl",                                // more archive copies
        "translate.goog", "translate.googleusercontent.com", "googleweblight.com", "cdn.ampproject.org",   // translate and AMP proxies
        "yandexcloud.net", "yandex.cloud",                                 // Yandex cloud hosting
    ]
    static let reservedForOwn = 15

    /// Everything, in rank order, without duplicates.
    static let builtIn: [String] = {
        var seen = Set<String>(), out: [String] = []
        for d in primary35 + rest where seen.insert(d).inserted { out.append(d) }
        return out
    }()
    static let builtInSet: Set<String> = Set(builtIn)
}