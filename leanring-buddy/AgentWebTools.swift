//
//  AgentWebTools.swift
//  leanring-buddy
//
//  Web access for agents: search (Brave Search API when a key is saved,
//  otherwise DuckDuckGo's HTML endpoint, which needs no key) and fetching
//  pages as readable text.
//

import Foundation

nonisolated struct WebSearchResult: Equatable {
    let title: String
    let url: String
    let snippet: String
}

nonisolated enum AgentWebTools {
    private static let browserLikeUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"

    private static let sharedURLSession: URLSession = {
        let sessionConfiguration = URLSessionConfiguration.default
        sessionConfiguration.timeoutIntervalForRequest = 25
        sessionConfiguration.timeoutIntervalForResource = 60
        sessionConfiguration.httpCookieStorage = nil
        return URLSession(configuration: sessionConfiguration)
    }()

    // MARK: - Search

    static func searchWeb(query: String, maximumResultCount: Int, braveSearchAPIKey: String?) async throws -> [WebSearchResult] {
        let clampedResultCount = min(max(maximumResultCount, 1), 15)
        if let braveSearchAPIKey, !braveSearchAPIKey.isEmpty {
            return try await searchWithBrave(query: query, maximumResultCount: clampedResultCount, apiKey: braveSearchAPIKey)
        }
        return try await searchWithDuckDuckGo(query: query, maximumResultCount: clampedResultCount)
    }

    private static func searchWithBrave(query: String, maximumResultCount: Int, apiKey: String) async throws -> [WebSearchResult] {
        var urlComponents = URLComponents(string: "https://api.search.brave.com/res/v1/web/search")!
        urlComponents.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "count", value: String(maximumResultCount))
        ]
        var urlRequest = URLRequest(url: urlComponents.url!)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "X-Subscription-Token")

        let (responseData, urlResponse) = try await sharedURLSession.data(for: urlRequest)
        let httpStatusCode = (urlResponse as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(httpStatusCode) else {
            throw AIChatClientError(
                httpStatusCode: httpStatusCode,
                providerMessage: String(data: responseData, encoding: .utf8) ?? "",
                providerDisplayName: "Brave Search"
            )
        }

        guard let responseObject = try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let webSection = responseObject["web"] as? [String: Any],
              let rawResults = webSection["results"] as? [[String: Any]] else {
            return []
        }

        return rawResults.prefix(maximumResultCount).compactMap { rawResult in
            guard let resultURL = rawResult["url"] as? String else { return nil }
            return WebSearchResult(
                title: HTMLTextExtractor.decodeHTMLEntities(HTMLTextExtractor.removeTags(rawResult["title"] as? String ?? resultURL)),
                url: resultURL,
                snippet: HTMLTextExtractor.decodeHTMLEntities(HTMLTextExtractor.removeTags(rawResult["description"] as? String ?? ""))
            )
        }
    }

    private static func searchWithDuckDuckGo(query: String, maximumResultCount: Int) async throws -> [WebSearchResult] {
        var urlComponents = URLComponents(string: "https://html.duckduckgo.com/html/")!
        urlComponents.queryItems = [URLQueryItem(name: "q", value: query)]
        var urlRequest = URLRequest(url: urlComponents.url!)
        urlRequest.setValue(browserLikeUserAgent, forHTTPHeaderField: "User-Agent")
        urlRequest.setValue("text/html", forHTTPHeaderField: "Accept")

        let (responseData, urlResponse) = try await sharedURLSession.data(for: urlRequest)
        let httpStatusCode = (urlResponse as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(httpStatusCode) else {
            throw AIChatClientError(
                httpStatusCode: httpStatusCode,
                providerMessage: "DuckDuckGo search failed. Add a Brave Search key in Settings → Agents for more reliable search.",
                providerDisplayName: "Web search"
            )
        }

        let resultsHTML = String(decoding: responseData, as: UTF8.self)
        let parsedResults = parseDuckDuckGoResults(html: resultsHTML)
        return Array(parsedResults.prefix(maximumResultCount))
    }

    /// Parses DuckDuckGo's HTML results page. Result links are redirect URLs
    /// carrying the real address in the `uddg` query parameter.
    static func parseDuckDuckGoResults(html: String) -> [WebSearchResult] {
        let linkPattern = #"<a[^>]*class="[^"]*result__a[^"]*"[^>]*href="([^"]+)"[^>]*>([\s\S]*?)</a>"#
        let snippetPattern = #"<a[^>]*class="[^"]*result__snippet[^"]*"[^>]*>([\s\S]*?)</a>"#
        guard let linkRegularExpression = try? NSRegularExpression(pattern: linkPattern, options: [.caseInsensitive]),
              let snippetRegularExpression = try? NSRegularExpression(pattern: snippetPattern, options: [.caseInsensitive]) else {
            return []
        }

        let fullRange = NSRange(html.startIndex..., in: html)
        let linkMatches = linkRegularExpression.matches(in: html, range: fullRange)
        let snippetMatches = snippetRegularExpression.matches(in: html, range: fullRange)

        var searchResults: [WebSearchResult] = []
        for (matchIndex, linkMatch) in linkMatches.enumerated() {
            guard let hrefRange = Range(linkMatch.range(at: 1), in: html),
                  let titleRange = Range(linkMatch.range(at: 2), in: html) else {
                continue
            }
            let rawHref = HTMLTextExtractor.decodeHTMLEntities(String(html[hrefRange]))
            let resolvedURL = resolveDuckDuckGoRedirect(rawHref)
            // Skip DuckDuckGo's own ad links.
            if resolvedURL.contains("duckduckgo.com/y.js") { continue }

            let resultTitle = HTMLTextExtractor.decodeHTMLEntities(HTMLTextExtractor.removeTags(String(html[titleRange])))
                .trimmingCharacters(in: .whitespacesAndNewlines)

            var resultSnippet = ""
            if matchIndex < snippetMatches.count,
               let snippetRange = Range(snippetMatches[matchIndex].range(at: 1), in: html) {
                resultSnippet = HTMLTextExtractor.decodeHTMLEntities(HTMLTextExtractor.removeTags(String(html[snippetRange])))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }

            searchResults.append(WebSearchResult(title: resultTitle, url: resolvedURL, snippet: resultSnippet))
        }
        return searchResults
    }

    private static func resolveDuckDuckGoRedirect(_ rawHref: String) -> String {
        let absoluteHref = rawHref.hasPrefix("//") ? "https:" + rawHref : rawHref
        guard let hrefComponents = URLComponents(string: absoluteHref),
              let redirectTarget = hrefComponents.queryItems?.first(where: { $0.name == "uddg" })?.value else {
            return absoluteHref
        }
        return redirectTarget
    }

    static func formatSearchResultsForModel(_ searchResults: [WebSearchResult], query: String) -> String {
        guard !searchResults.isEmpty else {
            return "No results for \"\(query)\". Try different wording."
        }
        var formattedLines: [String] = ["Search results for \"\(query)\":"]
        for (resultIndex, searchResult) in searchResults.enumerated() {
            formattedLines.append("\(resultIndex + 1). \(searchResult.title)\n   \(searchResult.url)\n   \(searchResult.snippet)")
        }
        return formattedLines.joined(separator: "\n")
    }

    // MARK: - Fetch

    /// Downloads a page and returns its readable text (title + body), trimmed
    /// to `maximumCharacterCount` so one page can't flood the model's context.
    static func fetchReadableText(fromURLString urlString: String, maximumCharacterCount: Int) async throws -> String {
        guard let pageURL = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let urlScheme = pageURL.scheme?.lowercased(),
              urlScheme == "http" || urlScheme == "https" else {
            return "That doesn't look like a web URL: \(urlString)"
        }

        var urlRequest = URLRequest(url: pageURL)
        urlRequest.setValue(browserLikeUserAgent, forHTTPHeaderField: "User-Agent")
        urlRequest.setValue("text/html,application/xhtml+xml,application/json,text/plain;q=0.9,*/*;q=0.5", forHTTPHeaderField: "Accept")

        let (responseData, urlResponse) = try await sharedURLSession.data(for: urlRequest)
        let httpResponse = urlResponse as? HTTPURLResponse
        let httpStatusCode = httpResponse?.statusCode ?? -1
        let contentType = (httpResponse?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()

        guard (200...299).contains(httpStatusCode) else {
            return "HTTP \(httpStatusCode) when fetching \(urlString)."
        }

        if contentType.contains("pdf") {
            return "\(urlString) is a PDF (\(responseData.count / 1024) KB). Download it with run_shell_command (curl) and read it, or summarize from search snippets."
        }

        let rawPageText = String(decoding: responseData, as: UTF8.self)
        let readableText: String
        if contentType.contains("html") || rawPageText.range(of: "<html", options: .caseInsensitive) != nil {
            readableText = HTMLTextExtractor.extractReadableText(fromHTML: rawPageText)
        } else {
            readableText = rawPageText
        }

        if readableText.count > maximumCharacterCount {
            return String(readableText.prefix(maximumCharacterCount)) + "\n\n[…truncated, \(readableText.count - maximumCharacterCount) more characters]"
        }
        return readableText
    }
}

/// Turns HTML into plain readable text without needing WebKit.
nonisolated enum HTMLTextExtractor {
    static func extractReadableText(fromHTML html: String) -> String {
        var workingText = html

        var pageTitle = ""
        if let titleRegularExpression = try? NSRegularExpression(pattern: "<title[^>]*>([\\s\\S]*?)</title>", options: [.caseInsensitive]),
           let titleMatch = titleRegularExpression.firstMatch(in: workingText, range: NSRange(workingText.startIndex..., in: workingText)),
           let titleRange = Range(titleMatch.range(at: 1), in: workingText) {
            pageTitle = decodeHTMLEntities(String(workingText[titleRange])).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Drop invisible or noisy blocks entirely.
        for blockTagName in ["script", "style", "noscript", "svg", "head", "nav", "footer", "iframe", "template"] {
            workingText = replacingMatches(in: workingText, pattern: "<\(blockTagName)[^>]*>[\\s\\S]*?</\(blockTagName)>", with: " ")
        }
        workingText = replacingMatches(in: workingText, pattern: "<!--[\\s\\S]*?-->", with: " ")

        // Turn block-level boundaries into line breaks before stripping tags.
        workingText = replacingMatches(in: workingText, pattern: "<br\\s*/?>", with: "\n")
        workingText = replacingMatches(in: workingText, pattern: "</(p|div|li|tr|h[1-6]|section|article|blockquote|pre|table)>", with: "\n")
        workingText = replacingMatches(in: workingText, pattern: "<li[^>]*>", with: "\n• ")
        workingText = replacingMatches(in: workingText, pattern: "<h[1-6][^>]*>", with: "\n## ")

        workingText = removeTags(workingText)
        workingText = decodeHTMLEntities(workingText)

        // Collapse whitespace while keeping paragraph breaks.
        let cleanedLines = workingText
            .components(separatedBy: .newlines)
            .map { line in
                line.components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")
            }
        var collapsedLines: [String] = []
        var previousLineWasEmpty = false
        for cleanedLine in cleanedLines {
            if cleanedLine.isEmpty {
                if !previousLineWasEmpty && !collapsedLines.isEmpty {
                    collapsedLines.append("")
                }
                previousLineWasEmpty = true
            } else {
                collapsedLines.append(cleanedLine)
                previousLineWasEmpty = false
            }
        }

        let bodyText = collapsedLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return pageTitle.isEmpty ? bodyText : "# \(pageTitle)\n\n\(bodyText)"
    }

    static func removeTags(_ text: String) -> String {
        replacingMatches(in: text, pattern: "<[^>]+>", with: "")
    }

    private static let namedEntityReplacements: [String: String] = [
        "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'",
        "&nbsp;": " ", "&mdash;": "—", "&ndash;": "–", "&hellip;": "…", "&rsquo;": "’",
        "&lsquo;": "‘", "&rdquo;": "”", "&ldquo;": "“", "&copy;": "©", "&reg;": "®", "&trade;": "™"
    ]

    static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var decodedText = text
        for (entity, replacement) in namedEntityReplacements where entity != "&amp;" {
            decodedText = decodedText.replacingOccurrences(of: entity, with: replacement)
        }

        // Numeric entities like &#8217; and &#x2019;
        if let numericEntityRegularExpression = try? NSRegularExpression(pattern: "&#(x?)([0-9a-fA-F]+);", options: []) {
            let numericMatches = numericEntityRegularExpression.matches(in: decodedText, range: NSRange(decodedText.startIndex..., in: decodedText))
            for numericMatch in numericMatches.reversed() {
                guard let fullRange = Range(numericMatch.range, in: decodedText),
                      let hexMarkerRange = Range(numericMatch.range(at: 1), in: decodedText),
                      let digitsRange = Range(numericMatch.range(at: 2), in: decodedText) else {
                    continue
                }
                let isHexadecimal = !decodedText[hexMarkerRange].isEmpty
                guard let scalarValue = UInt32(decodedText[digitsRange], radix: isHexadecimal ? 16 : 10),
                      let unicodeScalar = Unicode.Scalar(scalarValue) else {
                    continue
                }
                decodedText.replaceSubrange(fullRange, with: String(Character(unicodeScalar)))
            }
        }

        // &amp; last so "&amp;lt;" correctly becomes "&lt;" rather than "<".
        return decodedText.replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func replacingMatches(in text: String, pattern: String, with replacementTemplate: String) -> String {
        guard let regularExpression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        return regularExpression.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: replacementTemplate
        )
    }
}
