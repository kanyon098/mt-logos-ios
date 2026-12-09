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
    /// 1) Search engines with weak or no SafeSearch. Yandex first: its image search is the known loophole, and its cache
    ///    (turbopages) and short links re-serve pages too.
    static let weakSearch: [String] = [
        "yandex.com", "yandex.ru", "yandex.net", "yandex.kz", "yandex.by", "yandex.com.tr", "ya.ru",
        "yastatic.net", "yastat.net", "yadi.sk", "ya.cc", "turbopages.org", "xn--d1acpjx3f.xn--p1ai",
        "baidu.com", "sogou.com",
    ]
    /// 2) Web proxies and "unblockers" whose job is to open a page for you.
    static let webProxies: [String] = [
        "croxyproxy.com", "croxyproxy.rocks", "proxysite.com", "hide.me", "kproxy.com", "4everproxy.com",
        "proxyium.com", "hidemyass.com", "blockaway.net", "filterbypass.me", "vpnbook.com", "whoer.net",
    ]
    /// 3) Cache and archive copies of pages.
    static let cachesAndArchives: [String] = [
        "webcache.googleusercontent.com", "archive.ph", "archive.today", "archive.is", "cachedview.nl", "web.archive.org",
    ]
    /// 4) Translate and AMP proxies that re-serve a page from another address.
    static let translateAndAmp: [String] = [
        "translate.goog", "translate.googleusercontent.com", "googleweblight.com", "cdn.ampproject.org",
    ]

    /// 5) 2026-12-09 (build 79): the rest of Yandex. Build 80: ranked right after the search engines (above proxies, archives, translate) so that when the 50 cap forces a cut the lowest-risk entries go first, never Yandex. Apple matches a domain and its sub-addresses,
    ///    so yandex.az covers mail., images., passport. and sso.passport. under it. 11 entries, so the whole built-in list is exactly Apple's cap of 50 (yandexcloud.net and yandex.cloud, which are cloud hosting rather than a search loophole, are left to the DNS filter).
    static let moreYandex: [String] = [
        "yandex.co", "yandex.us", "nic.yandex", "yandex.az", "yandex.co.il", "yandex.com.ge", "yandex.md",
        "yandex.tj", "yandex.uz", "yandex.ua", "dzen.ru",
    ]

    /// Everything, in priority order, without duplicates.
    static let builtIn: [String] = {
        var seen = Set<String>(), out: [String] = []
        for d in weakSearch + moreYandex + webProxies + cachesAndArchives + translateAndAmp where seen.insert(d).inserted { out.append(d) }
        return out
    }()
    static let builtInSet: Set<String> = Set(builtIn)
}
