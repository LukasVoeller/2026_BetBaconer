import Foundation
import Observation
import WebKit

enum KicktippAutomationError: LocalizedError {
    case invalidCompetitionSlug
    case noBettingFieldsFound(debugInfo: String)
    case javaScriptError(String)

    var errorDescription: String? {
        switch self {
        case .invalidCompetitionSlug:
            return "Bitte einen gueltigen Kicktipp-Competition-Slug eintragen."
        case .noBettingFieldsFound:
            return "Keine Tippfelder gefunden. Details wurden in die Console geloggt."
        case let .javaScriptError(message):
            return message
        }
    }
}

@MainActor
@Observable
final class KicktippAutomation: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private(set) var currentCompetitionSlug: String?
    private(set) var isPageLoading = false
    private(set) var navigation: WKNavigation?
    private(set) var navigationError: Error?
    private(set) var cachedOdds: [BettingOdds] = []
    private(set) var cachedOddsLog: String = ""
    /// Matchday of the tip form read last (hidden `spieltagIndex` field), nil if the page does not show it.
    private(set) var formSpieltag: Int?

    /// Kicktipp origin; tests point it at a local scheme handler that serves Kicktipp-like pages.
    let baseURL: URL

    init(baseURL: URL = URL(string: "https://www.kicktipp.de")!, configuration: WKWebViewConfiguration? = nil) {
        let configuration = configuration ?? {
            let live = WKWebViewConfiguration()
            live.websiteDataStore = .default()
            return live
        }()
        self.baseURL = baseURL
        self.webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if self.navigation !== navigation {
            beginNavigation(navigation)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard self.navigation === navigation else { return }
        isPageLoading = false
        guard webView.url?.lastPathComponent == "tippabgabe" else { return }
        Task {
            let result = await self.extractOddsFromPage()
            guard self.navigation === navigation else { return }
            self.cachedOdds = result.odds
            self.cachedOddsLog = result.log
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard self.navigation === navigation else { return }
        navigationError = error
        isPageLoading = false
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }

    private func beginNavigation(_ navigation: WKNavigation?) {
        self.navigation = navigation
        navigationError = navigation == nil
            ? KicktippAutomationError.javaScriptError("Kicktipp-Navigation konnte nicht gestartet werden.")
            : nil
        isPageLoading = navigation != nil
        cachedOdds = []
        cachedOddsLog = ""
    }

    func isLoggedIn() async -> Bool {
        await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                let hasSession = cookies.contains { $0.domain.contains("kicktipp.de") }
                continuation.resume(returning: hasSession)
            }
        }
    }

    func openLogin() {
        beginNavigation(webView.load(URLRequest(url: baseURL.appendingPathComponent("info/profil/login"))))
    }

    func loadTippabgabe(for competitionSlug: String, spieltag: Int? = nil) throws {
        let trimmed = competitionSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
            throw KicktippAutomationError.invalidCompetitionSlug
        }
        currentCompetitionSlug = trimmed
        let query = spieltag.map { "?spieltagIndex=\($0)" } ?? ""
        beginNavigation(webView.load(URLRequest(url: URL(string: "\(baseURL.absoluteString)/\(trimmed)/tippabgabe\(query)")!)))
    }

    func loadCommunityOverview(for competitionSlug: String, spieltag: Int) throws {
        let trimmed = competitionSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
              let url = KicktippCommunityService.overviewURL(base: baseURL, slug: trimmed, spieltag: spieltag) else {
            throw KicktippAutomationError.invalidCompetitionSlug
        }
        beginNavigation(webView.load(URLRequest(url: url)))
    }

    /// Returns the decoded table plus the raw JSON for debug logging.
    func extractCommunityTable() async throws -> (table: CommunityTable, raw: String) {
        let raw = try await evaluateJavaScriptString(KicktippCommunityService.extractionScript)
        let table = try JSONDecoder().decode(CommunityTable.self, from: Data(raw.utf8))
        return (table, raw)
    }

    func extractOdds(competitionSlug: String) async -> (odds: [BettingOdds], log: String) {
        let trimmed = competitionSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        // Return cached odds that were extracted when the page finished loading
        if currentCompetitionSlug == trimmed, !cachedOdds.isEmpty {
            return (cachedOdds, "[Quoten] \(cachedOdds.count) gecachte Quoten verwendet.\n")
        }
        // Fallback: try live extraction
        return await extractOddsFromPage()
    }

    func extractOddsFromPage() async -> (odds: [BettingOdds], log: String) {
        let currentURL = webView.url?.absoluteString ?? ""

        let script = #"""
        (() => {
          const normalizeQuote = (value) => {
            if (!value) return null;
            const cleaned = String(value).trim().replace(',', '.');
            if (!/^\d+\.\d+$/.test(cleaned)) return null;
            return Number(cleaned) >= 1.01 ? cleaned : null;
          };

          const rows = Array.from(document.querySelectorAll('#tippabgabeSpiele tbody tr.datarow, tr')).filter(row => {
            const text = (row.innerText || '').trim();
            return text.length > 0 && /(\d+[\.,]\d+)/.test(text);
          });

          const extracted = [];
          for (const row of rows) {
            const teamNodes = [
              row.querySelector('[data-from="1"]'),
              row.querySelector('[data-from="2"]'),
              row.querySelector('.teamHome'),
              row.querySelector('.teamGuest'),
              row.querySelector('.heim'),
              row.querySelector('.gast')
            ].filter(Boolean);

            const cells = Array.from(row.querySelectorAll(':scope > td, :scope > th'));
            let heim = cells.find(cell => cell.classList.contains('col1'))?.textContent?.trim() || teamNodes[0]?.textContent?.trim() || '';
            let gast = cells.find(cell => cell.classList.contains('col2'))?.textContent?.trim() || teamNodes[1]?.textContent?.trim() || '';

            if (!heim || !gast) {
              const textCells = cells.filter(node => {
                const text = (node.textContent || '').trim();
                if (!text || text.length < 2) return false;
                if (/^\d+([\.,]\d+)?$/.test(text)) return false;
                if (/^[\d.:,\s]+$/.test(text)) return false;
                if (node.querySelector('input, select, .quote-text')) return false;
                return true;
              }).map(node => (node.textContent || '').trim());

              const uniqueTextCells = [...new Set(textCells)];
              heim = heim || uniqueTextCells[0] || '';
              gast = gast || uniqueTextCells[1] || '';
            }

            const selectorCandidates = [
              '.tippabgabe-quoten .quoteheim .quote-text',
              '.tippabgabe-quoten .quoteremis .quote-text',
              '.tippabgabe-quoten .quotegast .quote-text',
              '.quoteheim .quote-text',
              '.quoteremis .quote-text',
              '.quotegast .quote-text',
            ];

            // Kicktipp shows the odds as one text "1.85 / 3.90 / 4.10"; equal values must not collapse.
            const slashOdds = (row.innerText || '').match(/(\d+[.,]\d+)\s*\/\s*(\d+[.,]\d+)\s*\/\s*(\d+[.,]\d+)/);

            let heimQuote = (slashOdds && normalizeQuote(slashOdds[1]))
              || normalizeQuote(row.querySelector(selectorCandidates[0])?.textContent)
              || normalizeQuote(row.querySelector(selectorCandidates[3])?.textContent);
            let drawQuote = (slashOdds && normalizeQuote(slashOdds[2]))
              || normalizeQuote(row.querySelector(selectorCandidates[1])?.textContent)
              || normalizeQuote(row.querySelector(selectorCandidates[4])?.textContent);
            let gastQuote = (slashOdds && normalizeQuote(slashOdds[3]))
              || normalizeQuote(row.querySelector(selectorCandidates[2])?.textContent)
              || normalizeQuote(row.querySelector(selectorCandidates[5])?.textContent);

            if (!heimQuote || !drawQuote || !gastQuote) {
              const quoteNodes = Array.from(row.querySelectorAll('[class*="quote"], [class*="odds"], [data-odd], [data-quote]'))
                .map(node => normalizeQuote(node.textContent))
                .filter(Boolean);
              const uniqueQuotes = [...new Set(quoteNodes)];
              if (uniqueQuotes.length >= 3) {
                heimQuote = heimQuote || uniqueQuotes[0];
                drawQuote = drawQuote || uniqueQuotes[1];
                gastQuote = gastQuote || uniqueQuotes[2];
              }
            }

            if ((!heimQuote || !drawQuote || !gastQuote) && row.innerText) {
              const quoteMatches = Array.from(row.innerText.matchAll(/\b\d+[\.,]\d+\b/g)).map(match => normalizeQuote(match[0])).filter(Boolean);
              const uniqueQuotes = [...new Set(quoteMatches)].slice(-3);
              if (uniqueQuotes.length >= 3) {
                heimQuote = heimQuote || uniqueQuotes[0];
                drawQuote = drawQuote || uniqueQuotes[1];
                gastQuote = gastQuote || uniqueQuotes[2];
              }
            }

            if (heim && gast && heimQuote && drawQuote && gastQuote) {
              extracted.push({
                heim,
                gast,
                quoteHeim: heimQuote,
                quoteUnentschieden: drawQuote,
                quoteGast: gastQuote
              });
            }
          }

          if (!extracted.length) {
            return JSON.stringify({
              error: 'NO_SECTIONS',
              url: location.href,
              datarowCount: document.querySelectorAll('tr.datarow').length,
              trCount: document.querySelectorAll('tr').length,
              sampleRows: rows.slice(0, 5).map(row => (row.innerText || '').trim().slice(0, 300))
            });
          }

          return JSON.stringify({ odds: extracted, sectionCount: extracted.length });
        })();
        """#

        guard let raw = try? await evaluateJavaScriptString(script) else {
            return ([], "[Quoten] JS-Aufruf fehlgeschlagen (URL: \(currentURL))\n")
        }

        struct OddsPayload: Decodable {
            let heim: String
            let gast: String
            let quoteHeim: String
            let quoteUnentschieden: String
            let quoteGast: String
        }
        struct OddsResult: Decodable {
            let odds: [OddsPayload]?
            let sectionCount: Int?
            let error: String?
            let url: String?
            let datarowCount: Int?
            let trCount: Int?
        }

        guard let data = raw.data(using: .utf8),
              let result = try? JSONDecoder().decode(OddsResult.self, from: data) else {
            return ([], "[Quoten] JSON-Parsing fehlgeschlagen. Raw: \(raw.prefix(300))\n")
        }

        if let error = result.error {
            return ([], "[Quoten] \(error) – datarows=\(result.datarowCount ?? -1), trs=\(result.trCount ?? -1), URL=\(result.url ?? currentURL)\n")
        }

        let bettingOdds = (result.odds ?? []).map {
            BettingOdds(heim: $0.heim, gast: $0.gast,
                        quoteHeim: $0.quoteHeim,
                        quoteUnentschieden: $0.quoteUnentschieden,
                        quoteGast: $0.quoteGast)
        }
        return (bettingOdds, "[Quoten] \(bettingOdds.count) Quoten extrahiert aus \(result.sectionCount ?? 0) Sektionen (URL: \(currentURL))\n")
    }

    func extractMatchFields() async throws -> [KicktippMatchField] {
        let script = #"""
        (() => {
          // Try multiple selector strategies for different Kicktipp HTML versions
          const strategies = [
            { home: 'input[id$="_heimTipp"]',   guest: 'input[id$="_gastTipp"]' },
            { home: 'input[name*="heimTipp"]',  guest: 'input[name*="gastTipp"]' },
            { home: 'input[name*="tippHeim"]',  guest: 'input[name*="tippGast"]' },
            { home: 'input[name*="heim"]',      guest: 'input[name*="gast"]' },
          ];

          let homeInputs = [], guestInputs = [];
          let usedStrategy = null;
          for (const s of strategies) {
            homeInputs = Array.from(document.querySelectorAll(s.home));
            guestInputs = Array.from(document.querySelectorAll(s.guest));
            if (homeInputs.length > 0 && homeInputs.length === guestInputs.length) {
              usedStrategy = s;
              break;
            }
          }

          if (homeInputs.length === 0) {
            // Auto-collect debug info for diagnosis
            const allInputs = Array.from(document.querySelectorAll('input')).slice(0, 30).map(i => ({
              tag: i.tagName, type: i.type, id: i.id, name: i.name, value: i.value.slice(0, 20)
            }));
            const tables = Array.from(document.querySelectorAll('table')).map(t => t.className || t.id || '?');
            return JSON.stringify({
              error: 'NO_FIELDS',
              url: location.href,
              title: document.title,
              allInputs,
              tables,
              bodySnippet: document.body.innerText.slice(0, 500)
            });
          }

          if (homeInputs.length !== guestInputs.length) {
            return JSON.stringify({
              error: 'FIELD_MISMATCH',
              url: location.href,
              title: document.title,
              homeCount: homeInputs.length,
              guestCount: guestInputs.length,
              bodySnippet: document.body.innerText.slice(0, 500)
            });
          }

          const matches = homeInputs.map((homeInput, i) => {
            const guestInput = guestInputs[i];
            // Walk up to the row to find team name cells
            const row = homeInput.closest('tr');
            const cells = row ? Array.from(row.querySelectorAll(':scope > td')) : [];
            // Try to find team name cells: skip cells that contain only numbers/odds/inputs
            const textCells = cells.filter(td => {
              const t = (td.innerText || '').trim();
              return t.length > 2 && !/^[\d.:,\s]+$/.test(t) && !td.querySelector('input');
            });
            return {
              heim: (row?.querySelector('.col1')?.innerText || textCells[0]?.innerText || '').trim(),
              gast: (row?.querySelector('.col2')?.innerText || textCells[1]?.innerText || '').trim(),
              heimField: homeInput.name || homeInput.id,
              gastField: guestInput.name || guestInput.id,
              existingHeim: homeInput.value || '',
              existingGast: guestInput.value || ''
            };
          });

          // The form posts its matchday in a hidden field; the page title is the fallback.
          const hidden = document.querySelector('input[name="spieltagIndex"]')?.value;
          const title = (document.querySelector('.prevnextTitle')?.textContent || '').match(/(\d+)\.\s*Spieltag/);
          const spieltag = parseInt(hidden || (title && title[1]) || '', 10);
          return JSON.stringify({ matches, strategy: usedStrategy, spieltag: Number.isFinite(spieltag) ? spieltag : null });
        })();
        """#

        let raw = try await evaluateJavaScriptString(script)
        let data = Data(raw.utf8)

        // Check for debug/error payload
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let errorCode = obj["error"] as? String,
           errorCode == "NO_FIELDS" || errorCode == "FIELD_MISMATCH" {
            let debugInfo = raw
            throw KicktippAutomationError.noBettingFieldsFound(debugInfo: debugInfo)
        }

        // Parse successful result
        struct Result: Decodable {
            let matches: [KicktippMatchField]
            let spieltag: Int?
        }
        let result = try JSONDecoder().decode(Result.self, from: data)
        formSpieltag = result.spieltag
        if result.matches.isEmpty {
            throw KicktippAutomationError.noBettingFieldsFound(debugInfo: "Matches array empty. URL: \(webView.url?.absoluteString ?? "unknown")")
        }
        return result.matches
    }

    func applyTips(_ updates: [(field: KicktippMatchField, tip: SuggestedTip)]) async throws {
        let payload = updates.map {
            [
                "heimField": $0.field.heimField,
                "gastField": $0.field.gastField,
                "heimValue": String($0.tip.toreHeim),
                "gastValue": String($0.tip.toreGast),
            ]
        }
        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        guard let jsonString = String(data: jsonData, encoding: .utf8) else {
            throw KicktippAutomationError.javaScriptError("Kicktipp-Payload konnte nicht serialisiert werden.")
        }

        let script = """
        (() => {
          const updates = \(jsonString);
          const missing = [];
          let applied = 0;
          for (const update of updates) {
            const homeInput = document.getElementsByName(update.heimField)[0] || document.getElementById(update.heimField);
            const guestInput = document.getElementsByName(update.gastField)[0] || document.getElementById(update.gastField);
            if (!homeInput || !guestInput) {
              missing.push(update.heimField + '/' + update.gastField);
              continue;
            }
            homeInput.value = update.heimValue;
            guestInput.value = update.gastValue;
            homeInput.dispatchEvent(new Event('input', { bubbles: true }));
            guestInput.dispatchEvent(new Event('input', { bubbles: true }));
            homeInput.dispatchEvent(new Event('change', { bubbles: true }));
            guestInput.dispatchEvent(new Event('change', { bubbles: true }));
            applied++;
          }
          if (applied !== updates.length) {
            throw new Error(`Nur ${applied}/${updates.length} Kicktipp-Feldpaare gesetzt. Fehlend: ${missing.join(', ')}`);
          }
          return 'ok';
        })();
        """

        try await evaluateJavaScriptVoid(script)
    }

    func applySeasonQuestionTips(_ tips: [SeasonQuestionTip]) async throws {
        guard !tips.isEmpty else { return }

        let payload = tips.map { ["question": $0.question, "answers": $0.answers] as [String: Any] }
        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        guard let jsonString = String(data: jsonData, encoding: .utf8) else {
            throw KicktippAutomationError.javaScriptError("Saisonfragen-Payload konnte nicht serialisiert werden.")
        }

        let script = #"""
        (() => {
          const tips = __TIPS__;
          const normalize = value => String(value || '')
            .normalize('NFD').replace(/[\u0300-\u036f]/g, '')
            .toLowerCase().replace(/[^a-z0-9]/g, '');
          const same = (a, b) => {
            const left = normalize(a);
            const right = normalize(b);
            if (!left || !right) return false;
            return left === right || left.includes(right) || right.includes(left);
          };
          const rows = Array.from(document.querySelectorAll('#tippabgabeFragen tbody tr.datarow'));
          const failures = [];
          let applied = 0;
          let expected = 0;

          for (const tip of tips) {
            const questionKey = normalize(tip.question);
            const row = questionKey && rows.find(row => {
              const text = normalize(row.querySelector('.col1')?.textContent || row.textContent);
              return text && (text.includes(questionKey) || questionKey.includes(text));
            });
            if (!row) {
              failures.push(`Frage nicht gefunden: ${tip.question}`);
              continue;
            }

            const selects = Array.from(row.querySelectorAll('select'));
            expected += Math.min((tip.answers || []).length, selects.length);
            (tip.answers || []).slice(0, selects.length).forEach((answer, index) => {
              const select = selects[index];
              const options = Array.from(select.options);
              const option = options.find(option => normalize(option.textContent) === normalize(answer))
                || options.find(option => same(option.textContent, answer));
              if (!option) {
                failures.push(`Antwort nicht gefunden: ${tip.question} -> ${answer}`);
                return;
              }
              select.value = option.value;
              select.dispatchEvent(new Event('input', { bubbles: true }));
              select.dispatchEvent(new Event('change', { bubbles: true }));
              applied++;
            });
          }
          if (failures.length || applied !== expected) {
            throw new Error(`Nur ${applied}/${expected} Saisonfragen-Antworten gesetzt. ${failures.join('; ')}`);
          }
        })();
        """#.replacingOccurrences(of: "__TIPS__", with: jsonString)

        try await evaluateJavaScriptVoid(script)
    }

    func submitTips() async throws {
        let script = #"""
        (() => {
          const field = document.querySelector('input[id$="_heimTipp"], input[name*="heimTipp"], input[name*="tippHeim"], input[name*="heim"], #tippabgabeFragen select');
          const form = field?.closest('form');
          if (!form) {
            throw new Error('Kein Tippabgabe-Formular gefunden.');
          }
          const submitButton = form.querySelector('[type="submit"], button[name="submitbutton"], input[name="submitbutton"]');
          if (submitButton) {
            submitButton.click();
          } else if (form.requestSubmit) {
            form.requestSubmit();
          } else {
            form.submit();
          }
          return 'submitted';
        })();
        """#

        try await evaluateJavaScriptVoid(script)
    }

    nonisolated static func javaScriptError(_ error: Error) -> KicktippAutomationError {
        let info = (error as NSError).userInfo
        let message = info["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
        let line = (info["WKJavaScriptExceptionLineNumber"] as? NSNumber).map { " (JavaScript-Zeile \($0))" } ?? ""
        return .javaScriptError(message + line)
    }

    private func evaluateJavaScriptString(_ script: String) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            webView.evaluateJavaScript(script) { result, error in
                if let error {
                    continuation.resume(throwing: Self.javaScriptError(error))
                } else if let value = result as? String {
                    continuation.resume(returning: value)
                } else {
                    continuation.resume(throwing: KicktippAutomationError.javaScriptError("JavaScript lieferte keinen String zurück."))
                }
            }
        }
    }

    private func evaluateJavaScriptVoid(_ script: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            webView.evaluateJavaScript(script) { _, error in
                if let error {
                    continuation.resume(throwing: Self.javaScriptError(error))
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }
}
