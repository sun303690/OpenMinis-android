import Foundation
import SwiftUI
import UIKit

/// [T-soul-custom-icon] Encode/decode for the Soul identity icon when the
/// user picks an image rather than an emoji.
///
/// Lives in this file rather than its own because `Agent/Session` is a plain
/// Xcode group, not a synchronized one — a new file there means editing
/// `project.pbxproj`, which several sessions contend over.
enum SoulIconImage {
    /// Rendered edge, in points, of the largest surface that shows the icon
    /// (the Soul Settings preview card; the chat header draws it at 18pt).
    static let renderPoints: CGFloat = 32
    /// Stored edge in pixels — the render size at @3x, so the icon is crisp
    /// on every current device and never larger than it needs to be.
    static let storedPixels: CGFloat = renderPoints * 3

    private static let prefix = "data:image/png;base64,"

    static func isDataURI(_ s: String) -> Bool { s.hasPrefix(prefix) }

    /// Why an image was refused.
    ///
    /// [T-soul-icon-opaque-rounded] `opaque` is gone. It used to reject any
    /// image without an alpha channel, on the reasoning that an unframed
    /// opaque rectangle reads as a broken tile. That reasoning was about
    /// PRESENTATION, and it is now handled where it belongs: `SoulIconView`
    /// clips every image to a rounded rectangle, so a JPEG or a flattened PNG
    /// renders as a normal small avatar. Keeping the refusal would have meant
    /// turning away the majority of images a user might pick, to solve a
    /// problem the renderer already solves.
    enum RejectionReason: Error {
        case unreadable
    }

    /// Normalize a picked image into the stored form: square, downscaled,
    /// PNG, base64 data URI.
    ///
    /// Accepts opaque and transparent images alike — anything UIKit can
    /// decode. Re-encoding to PNG regardless keeps one stored format (so
    /// `isDataURI`'s single prefix stays valid) and preserves alpha when the
    /// source had it.
    static func encode(_ image: UIImage) -> Result<String, RejectionReason> {
        guard image.cgImage != nil else { return .failure(.unreadable) }

        let square = squareCropped(image)
        // Square and bounded: the chat header's row height is a hardcoded
        // layout estimate (28pt), so a non-square icon there would fight the
        // measured height. Cropping here means every consumer can assume 1:1.
        let side = min(storedPixels, max(square.size.width, square.size.height) * square.scale)
        let target = CGSize(width: side, height: side)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1              // size is already in pixels
        format.opaque = false         // preserve alpha
        let scaled = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            square.draw(in: CGRect(origin: .zero, size: target))
        }

        guard let png = scaled.pngData() else { return .failure(.unreadable) }
        return .success(prefix + png.base64EncodedString())
    }

    /// Decode a stored data URI back to an image. Returns nil for an emoji
    /// value or anything malformed, so callers can fall back to text.
    static func decode(_ value: String) -> UIImage? {
        guard isDataURI(value) else { return nil }
        let b64 = String(value.dropFirst(prefix.count))
        guard let data = Data(base64Encoded: b64) else { return nil }
        return UIImage(data: data)
    }

    /// [T-soul-icon-sidecar] The sidecar filename stored in `icon:` when the
    /// icon is an image. A bare filename, not a path — it always sits next to
    /// SOUL.md, and a relative name keeps the yaml portable across the
    /// app-container UUID changes that make absolute paths worthless.
    static let sidecarName = "SOUL.icon.png"

    /// [T-soul-multi-persona] Per-persona sidecar name. The legacy persona
    /// (SOUL.md) keeps `SOUL.icon.png` so a build predating multi-persona — and
    /// every existing backup / sync payload — still resolves its icon; every
    /// other persona gets `<id>.icon.png` beside its own `.md`.
    static func sidecarName(for personaId: String) -> String {
        personaId == SoulPersona.legacyId ? sidecarName : "\(personaId).icon.png"
    }

    /// True when `value` names a sidecar file rather than holding bytes.
    ///
    /// [T-soul-multi-persona] Matched by shape, not against one constant: each
    /// persona has its own sidecar, so an equality test on `sidecarName` would
    /// leave every non-legacy icon rendering as the literal text
    /// "<uuid>.icon.png". Still restricted to a bare `*.icon.png` name — no
    /// path separators — so the value can never be a path.
    static func isSidecarRef(_ s: String) -> Bool {
        guard s.hasSuffix(".icon.png") else { return false }
        return !s.contains("/") && !s.contains("\\")
    }

    /// Raw PNG bytes behind a stored data URI, or nil if not a data URI.
    static func pngData(from dataURI: String) -> Data? {
        guard isDataURI(dataURI) else { return nil }
        return Data(base64Encoded: String(dataURI.dropFirst(prefix.count)))
    }

    /// Wrap raw PNG bytes back into the canonical stored data URI.
    static func dataURI(fromPNG data: Data) -> String {
        prefix + data.base64EncodedString()
    }

    /// Centre-crop to 1:1, keeping the shorter edge.
    private static func squareCropped(_ image: UIImage) -> UIImage {
        let w = image.size.width, h = image.size.height
        guard w != h, w > 0, h > 0 else { return image }
        let side = min(w, h)
        let origin = CGPoint(x: (w - side) / 2, y: (h - side) / 2)

        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side),
                                       format: format).image { _ in
            image.draw(at: CGPoint(x: -origin.x, y: -origin.y))
        }
    }
}

/// [T-soul-icon-config-images] Turns whatever `minis-config set soul.icon`
/// was given into a stored icon value, so the tool and the Settings picker
/// end up applying the SAME rules.
///
/// The picker path is `SoulIconImage.encode` and nothing here re-implements
/// it: every image source below decodes to a `UIImage` and then goes through
/// that one function, so alpha rejection, square cropping, the 96px cap and
/// PNG re-encoding are shared by construction rather than by copy.
///
/// Why resolution happens HERE and not in the field's `writer`:
/// `ConfigField.write` is synchronous and `@MainActor`, but an https source
/// has to be downloaded. `ConfigOffloadBridge.performWriteBatch` is already
/// `async`, so the bridge resolves the source to a finished data URI during
/// the resolve phase — before the confirmation sheet — and the writer stays
/// synchronous and network-free. That also means the user confirms a change
/// whose image has already been fetched and validated: the sheet cannot
/// promise something the write then fails to deliver.
enum SoulIconSource {
    /// Ceiling on what any source may expand to in memory before decoding.
    /// Generous next to a real icon (a 96px PNG is ~1-4 KB) and small enough
    /// that a hostile or mistaken input cannot exhaust memory.
    static let maxSourceBytes = 8 * 1024 * 1024

    /// Hard cap on the base64 text accepted as a literal argument. Bounds the
    /// tool-call payload itself, before any decoding happens.
    static let maxInlineBase64Chars = 12 * 1024 * 1024

    /// Wall-clock budget for an http(s) fetch.
    static let downloadTimeout: TimeInterval = 15

    /// Cap on the stored data URI. Mirrors Android's
    /// `SoulIcon.MAX_DATA_URI_CHARS` — the value syncs between platforms, so
    /// a value one side would refuse to load must not be storable on the other.
    static let maxStoredChars = 64 * 1024

    enum SourceError: LocalizedError {
        case tooLarge(String)
        case notAnImage(String)
        case unreadable
        case notFound(String)
        case outsideAllowedDirs(String)
        case badURL(String)
        case blockedHost(String)
        case httpStatus(Int)
        case network(String)
        case storedTooLarge(Int)

        var errorDescription: String? {
            switch self {
            case .tooLarge(let what):
                return "\(what) — the limit is \(maxSourceBytes / 1024 / 1024) MB"
            case .notAnImage(let detail):
                return "that isn't a decodable image (\(detail))"
            case .unreadable:
                return "the image could not be re-encoded"
            case .notFound(let p):
                return "no file at \(p)"
            case .outsideAllowedDirs(let p):
                return "\(p) is outside the directories this tool may read. "
                     + "Use a minis:// URL (e.g. minis://attachments/icon.png) "
                     + "or a path under the session's minis directories."
            case .badURL(let s):
                return "couldn't parse '\(s)' as an image source"
            case .blockedHost(let h):
                return "refusing to fetch from '\(h)': only public http(s) "
                     + "hosts are allowed"
            case .httpStatus(let code):
                return "the server returned HTTP \(code)"
            case .network(let msg):
                return "download failed: \(msg)"
            case .storedTooLarge(let n):
                return "the encoded icon is \(n) chars, over the \(maxStoredChars) limit"
            }
        }
    }

    /// True when `raw` should be treated as an image source rather than as an
    /// emoji. Deliberately generous: anything that is clearly not a one-glyph
    /// emoji gets routed here so the user sees a real diagnostic instead of
    /// "icon must be a single emoji".
    static func looksLikeImageSource(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return false }
        if s.hasPrefix("data:") { return true }
        if s.hasPrefix("minis://") { return true }
        if s.hasPrefix("http://") || s.hasPrefix("https://") { return true }
        if s.hasPrefix("/") || s.hasPrefix("~/") { return true }
        // A bare base64 blob: long, and only base64 characters. The length
        // floor keeps short emoji/text from being misread as base64.
        if s.count > 64, isProbablyBareBase64(s) { return true }
        return false
    }

    /// Resolve any accepted source to a stored `data:image/png;base64,…` URI.
    /// Never returns a path or a remote URL: an address is an import source
    /// only, so a cleaned-up attachment or a different device cannot leave the
    /// icon dangling.
    static func resolveToDataURI(_ raw: String) async throws -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // Already stored form — re-encode anyway rather than trusting it, so a
        // hand-written data URI gets the same alpha/size treatment as a picked
        // image and cannot smuggle in an oversized or opaque payload.
        let data: Data
        if s.hasPrefix("data:") {
            data = try decodeDataURI(s)
        } else if s.hasPrefix("minis://") {
            data = try readMinisURL(s)
        } else if s.hasPrefix("http://") || s.hasPrefix("https://") {
            data = try await download(s)
        } else if s.hasPrefix("/") || s.hasPrefix("~/") {
            data = try readLocalPath(s)
        } else if isProbablyBareBase64(s) {
            guard s.count <= maxInlineBase64Chars else {
                throw SourceError.tooLarge("the base64 argument is \(s.count) chars")
            }
            guard let d = Data(base64Encoded: s, options: [.ignoreUnknownCharacters]) else {
                throw SourceError.notAnImage("not valid base64")
            }
            data = d
        } else {
            throw SourceError.badURL(s)
        }

        guard data.count <= maxSourceBytes else {
            throw SourceError.tooLarge("the image is \(data.count / 1024) KB")
        }
        guard let image = UIImage(data: data) else {
            throw SourceError.notAnImage("\(data.count) bytes that no image decoder accepted")
        }

        // The shared rules. Not reimplemented — this is the picker's function.
        switch SoulIconImage.encode(image) {
        case .failure(.unreadable): throw SourceError.unreadable
        case .success(let uri):
            guard uri.count <= maxStoredChars else {
                throw SourceError.storedTooLarge(uri.count)
            }
            return uri
        }
    }

    // MARK: - Sources

    private static func decodeDataURI(_ s: String) throws -> Data {
        guard s.count <= maxInlineBase64Chars else {
            throw SourceError.tooLarge("the data URI is \(s.count) chars")
        }
        guard let comma = s.firstIndex(of: ",") else {
            throw SourceError.notAnImage("malformed data URI (no comma)")
        }
        let meta = String(s[s.startIndex..<comma])
        guard meta.contains(";base64") else {
            throw SourceError.notAnImage("only base64 data URIs are supported")
        }
        let b64 = String(s[s.index(after: comma)...])
        guard let d = Data(base64Encoded: b64, options: [.ignoreUnknownCharacters]) else {
            throw SourceError.notAnImage("the data URI payload is not valid base64")
        }
        return d
    }

    /// `minis://` goes through the app's own resolver, which is what enforces
    /// session scoping — this must not reach into another session's files.
    private static func readMinisURL(_ s: String) throws -> Data {
        guard let url = URL(string: s) else { throw SourceError.badURL(s) }
        guard let fileURL = AIChatViewModel.resolveMinisURL(url) else {
            throw SourceError.notFound(s)
        }
        return try readFile(at: fileURL, label: s)
    }

    /// A raw filesystem path is accepted only inside the minis persistent
    /// tree. Everything else in the container (Keychain-adjacent plists, other
    /// apps' shared data, the rootfs) stays unreadable through this tool.
    private static func readLocalPath(_ s: String) throws -> Data {
        let expanded = (s as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        guard let root = containingAllowedRoot(for: url) else {
            throw SourceError.outsideAllowedDirs(expanded)
        }
        _ = root
        return try readFile(at: url, label: expanded)
    }

    /// Canonical containment: resolve BOTH sides through the filesystem before
    /// comparing, so a symlink inside an allowed directory cannot point out of
    /// it, and so /var vs /private/var does not produce a false mismatch.
    /// Same construction as `BackupZipExtractor.safeDestination`.
    private static func containingAllowedRoot(for url: URL) -> URL? {
        let target = url.standardizedFileURL.resolvingSymlinksInPath().path
        for root in allowedRoots() {
            let base = root.standardizedFileURL.resolvingSymlinksInPath().path
            if target == base || target.hasPrefix(base + "/") { return root }
        }
        return nil
    }

    /// The directories a config-driven read may touch. Session-scoped dirs use
    /// the ACTIVE session only, matching `resolveMinisURL`'s isolation rule.
    private static func allowedRoots() -> [URL] {
        var roots: [URL] = [
            AIChatViewModel.minisSkillsPersistentDir,
            AIChatViewModel.minisMemoryPersistentDir,
            AIChatViewModel.minisSharedPersistentDir,
        ]
        if let sid = AIChatViewModel.activeSessionId {
            roots.append(AIChatViewModel.minisPersistentBase
                .appendingPathComponent(sid, isDirectory: true))
        }
        return roots
    }

    private static func readFile(at url: URL, label: String) throws -> Data {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            throw SourceError.notFound(label)
        }
        // Check the size on the way in: reading first and measuring after
        // would already have spent the memory this cap exists to protect.
        if let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int),
           size > maxSourceBytes {
            throw SourceError.tooLarge("\(label) is \(size / 1024 / 1024) MB")
        }
        guard let data = fm.contents(atPath: url.path) else {
            throw SourceError.notFound(label)
        }
        return data
    }

    // MARK: - http(s)

    /// Fetch an image over http(s) with an allow-list, a deadline and a size
    /// cap. The host checks are anti-SSRF: this runs on behalf of a model, so
    /// a URL it invents must not become a probe of the LAN or of link-local
    /// metadata endpoints.
    private static func download(_ s: String) async throws -> Data {
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased() else {
            throw SourceError.badURL(s)
        }
        guard scheme == "http" || scheme == "https" else {
            throw SourceError.badURL(s)
        }
        guard let host = url.host, !host.isEmpty else { throw SourceError.badURL(s) }
        guard !isBlockedHost(host) else { throw SourceError.blockedHost(host) }

        var req = URLRequest(url: url)
        req.timeoutInterval = downloadTimeout
        req.httpMethod = "GET"
        req.setValue("image/*", forHTTPHeaderField: "Accept")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = downloadTimeout
        cfg.timeoutIntervalForResource = downloadTimeout
        cfg.httpCookieStorage = nil          // no ambient credentials
        cfg.urlCredentialStorage = nil
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw SourceError.network(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse {
            guard (200...299).contains(http.statusCode) else {
                throw SourceError.httpStatus(http.statusCode)
            }
            // A redirect could have landed somewhere private; re-check.
            if let finalHost = http.url?.host, isBlockedHost(finalHost) {
                throw SourceError.blockedHost(finalHost)
            }
        }
        guard data.count <= maxSourceBytes else {
            throw SourceError.tooLarge("the download is \(data.count / 1024) KB")
        }
        // MIME is advisory only — the real check is whether it decodes, which
        // the caller does next. A server that mislabels a valid PNG should
        // still work; a server that sends HTML will fail at decode with a
        // clearer message than a MIME mismatch would give.
        return data
    }

    /// Loopback, link-local, and RFC1918 space, plus the metadata addresses.
    /// Literal-IP matching only: resolving a hostname here would be a TOCTOU
    /// race against the connection's own resolution, so hostnames are allowed
    /// and the URLSession is instead denied ambient credentials.
    static func isBlockedHost(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h == "localhost" || h.hasSuffix(".localhost") || h.hasSuffix(".local") { return true }
        if h == "::1" || h == "0:0:0:0:0:0:0:1" { return true }
        // IPv6 unique-local / link-local
        if h.hasPrefix("fc") || h.hasPrefix("fd") || h.hasPrefix("fe80:") { return true }

        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, let a = Int(parts[0]), let b = Int(parts[1]),
              Int(parts[2]) != nil, Int(parts[3]) != nil else {
            return false        // a hostname, not a literal IPv4
        }
        switch a {
        case 0, 10, 127: return true                    // this-network, private, loopback
        case 169 where b == 254: return true            // link-local + AWS/GCP metadata
        case 172 where (16...31).contains(b): return true
        case 192 where b == 168: return true
        case 100 where (64...127).contains(b): return true  // CGNAT
        default: return false
        }
    }

    private static func isProbablyBareBase64(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=\n\r")
        return s.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

/// [T-soul-custom-icon] The Soul identity icon, rendered the same way
/// everywhere it appears.
///
/// Shared so every surface (Soul Settings preview at 32pt, the settings
/// picker sheet, chat turn header at 18pt) cannot drift apart: they differ
/// only in `size`. The image branch is drawn 1:1 — `encode` already
/// guaranteed a square, so this cannot distort.
///
/// [T-soul-icon-opaque-rounded] The image clip is a CONTINUOUS ROUNDED
/// RECTANGLE, and that is the single place the shape is decided. Since
/// opaque images are now accepted, the renderer is what stops a JPEG from
/// reading as a hard-edged tile — so the corner treatment has to live in the
/// shared component, not at each call site, or one surface would inevitably
/// miss it.
///
/// Rounded rather than a circle: at 18pt a circular mask eats the corners of
/// a small avatar (logos and faces lose noticeably more), and the request was
/// explicitly for a soft edge, not a crop to round. The radius scales with
/// `size` so the 18pt header and the 32pt card look like the same shape
/// rather than one looking markedly boxier than the other.
struct SoulIconView: View {
    let icon: String
    let size: CGFloat
    /// Gradient used for the default sparkle in the chat header. Nil renders
    /// the plain emoji glyph, which is what the settings card wants.
    var sparkleGradient: LinearGradient? = nil
    /// Explicit corner radius, overriding the proportional default. The chat
    /// header pins its own value so the shape stays where it was tuned by eye
    /// rather than drifting whenever `size` is adjusted.
    var cornerRadius: CGFloat? = nil

    /// ~22% of the edge: iOS's own app-icon "squircle" proportion, which
    /// reads as rounded at small sizes without rounding away image content.
    static func cornerRadius(for size: CGFloat) -> CGFloat { size * 0.22 }

    private var resolvedCornerRadius: CGFloat {
        cornerRadius ?? Self.cornerRadius(for: size)
    }

    var body: some View {
        if let image = SoulIconImage.decode(icon) {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: resolvedCornerRadius,
                                            style: .continuous))
        } else if icon.isEmpty, let gradient = sparkleGradient {
            // Default: keep the SF Symbol so the chat header's existing
            // gradient treatment is untouched for users who never set one.
            Image(systemName: "sparkles")
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(gradient)
        } else {
            // A user-chosen emoji, or the default sparkle where no gradient
            // was requested.
            Text(icon.isEmpty ? "✨" : icon)
                .font(.system(size: size))
        }
    }
}

/// Persistent personality/identity file living alongside GLOBAL.md and the
/// daily memory logs. Two-part format: YAML frontmatter (delimited by `---`)
/// followed by a Markdown body. The body is injected as Layer 1 of the
/// system prompt; the `name` / `emoji` fields drive the chat bubble header.
struct SoulMetadata: Equatable {
    var name: String
    /// Raw `emoji` value parsed from SOUL.md. Preserved on disk for
    /// backward compatibility but NOT shown anywhere in the UI: the chat
    /// bubble header and Soul Settings preview always render
    /// `displayEmoji` (a fixed sparkles glyph). User-customized emoji
    /// was removed; this field is round-tripped untouched if the file
    /// already has one.
    var emoji: String
    var style: String
    /// `"auto"`, `"zh"`, `"en"`, or any free-form tag.
    var lang: String

    /// [T-soul-custom-icon] User-chosen identity icon. Either a short
    /// literal (an emoji) or a `data:image/png;base64,…` URI produced by
    /// `SoulIconImage.encode`. Empty means "use the default sparkle".
    ///
    /// This lives in SOUL.md frontmatter, NOT in the body, and that is
    /// load-bearing: `identitySection()` builds the system prompt from a
    /// fixed whitelist (`name` / `style` / body) and never serializes
    /// frontmatter wholesale, so a ~20 KB data URI here costs zero prompt
    /// tokens. Putting it in the body would both burn context and inflate
    /// the body size hint.
    var icon: String

    /// The icon shown in every UI surface (chat bubble header, Soul
    /// Settings preview card): the user's `icon` when set, else the
    /// canonical sparkle.
    ///
    /// `emoji` is deliberately NOT consulted. That field belongs to the
    /// removed pre-2026-05 customization (see its comment); reviving it
    /// implicitly would resurrect a value users last set under different
    /// UI they may not remember. `icon` is opt-in from a fresh choice.
    var displayIcon: String { icon.isEmpty ? "✨" : icon }

    /// True when `icon` holds an image rather than a text glyph, i.e. the
    /// UI must decode it instead of rendering it as a `Text`.
    var iconIsImage: Bool { SoulIconImage.isDataURI(icon) }

    /// Retained so existing call sites keep compiling and keep meaning
    /// "the fixed sparkle". Prefer `displayIcon`.
    var displayEmoji: String { "✨" }

    static let `default` = SoulMetadata(
        name: "Minis",
        // Default emoji is intentionally empty — the UI uses the fixed
        // `displayEmoji` sparkle and serialize() no longer writes the
        // `emoji:` line. Kept on the struct only so the parser can
        // round-trip an `emoji: "..."` line that survives in an old
        // user-authored SOUL.md (next save will drop it on disk too).
        emoji: "",
        // Default style is also empty so the user fills it in themselves
        // (UI shows a placeholder hint). Avoids shipping an opinionated
        // baseline that users have to first delete before authoring their
        // own.
        style: "",
        lang: "auto",
        // No icon by default — `displayIcon` falls back to the sparkle, so
        // an untouched SOUL.md serializes without an `icon:` line at all.
        icon: ""
    )
}

/// Result of parsing a SOUL.md file. `body` is the Markdown body with
/// frontmatter stripped (trimmed of leading newlines).
struct SoulFile: Equatable {
    var metadata: SoulMetadata
    var body: String
}

enum SoulMDParser {

    /// Parse a SOUL.md file content into metadata + body. When the file has
    /// no frontmatter, the entire text is treated as body and metadata
    /// falls back to default. Designed to be lossless enough that
    /// `serialize(parse(s)) == s` for files this app writes itself.
    static func parse(_ source: String) -> SoulFile {
        let trimmedLeading = source.drop(while: { $0 == "\n" || $0 == "\r" })
        // Frontmatter must start with "---" on its own line and end with
        // another "---" on its own line. Otherwise return as plain body.
        guard trimmedLeading.hasPrefix("---") else {
            return SoulFile(metadata: .default, body: source)
        }
        let lines = String(trimmedLeading).components(separatedBy: "\n")
        // First line is the opening "---". Find the matching closing "---".
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let closeIdx = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" })
        else {
            return SoulFile(metadata: .default, body: source)
        }
        let frontmatterLines = Array(lines[1..<closeIdx])
        let bodyLines = Array(lines[(closeIdx + 1)...])
        let body = bodyLines.joined(separator: "\n").drop(while: { $0 == "\n" || $0 == "\r" })
        var meta = SoulMetadata.default
        for raw in frontmatterLines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            // Strip optional surrounding double quotes; otherwise take raw.
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            // [T-soul-frontmatter-one-line] Undo `escape`'s control-character
            // encoding. Without this a round-trip was lossy in one direction:
            // a name or style containing a newline was written as the two
            // characters \n (so the frontmatter stayed one line), but read back
            // as a literal backslash-n.
            value = Self.unescape(value)
            switch key {
            case "name":  if !value.isEmpty { meta.name = value }
            case "emoji": if !value.isEmpty { meta.emoji = value }
            // [T-soul-custom-icon] The value may be a data URI, which itself
            // contains a colon (`data:image/png;base64,…`). Safe here because
            // the split above uses `firstIndex(of: ":")` — the key is
            // everything before the FIRST colon and the rest is taken whole.
            case "icon":  meta.icon = value
            case "style": meta.style = value
            case "lang":  if !value.isEmpty { meta.lang = value }
            default: break
            }
        }
        return SoulFile(metadata: meta, body: String(body))
    }

    /// Serialize back to SOUL.md text. Emits name / style / lang, plus
    /// `icon` when the user has set one, followed by an empty line and the
    /// body.
    ///
    /// The `emoji` field is deliberately NOT written — the UI is locked to
    /// a fixed sparkle (`displayEmoji`), so persisting a `emoji:` line would
    /// imply user-controlled customization that doesn't exist. Old files
    /// containing `emoji: "..."` still parse cleanly (the value is kept in
    /// memory for round-trip safety) but the line is dropped on the next
    /// save, naturally migrating disk state to the new schema.
    ///
    /// [T-soul-custom-icon] `icon` IS written — unlike `emoji`, it backs a
    /// live feature, so dropping it would mean the setting could not persist.
    /// Written only when non-empty so an untouched file keeps its existing
    /// 3-key shape.
    ///
    /// Known and accepted: a build predating this field parses `icon:` fine
    /// (unknown keys hit `default: break`) but its serializer omits it, so
    /// saving Soul on an older device drops the icon and that deletion syncs
    /// back. Same one-way migration the `emoji` removal relied on.
    static func serialize(_ file: SoulFile) -> String {
        var out = "---\n"
        out += "name: \"\(escape(file.metadata.name))\"\n"
        if !file.metadata.icon.isEmpty {
            out += "icon: \"\(escape(file.metadata.icon))\"\n"
        }
        out += "style: \"\(escape(file.metadata.style))\"\n"
        out += "lang: \"\(escape(file.metadata.lang))\"\n"
        out += "---\n\n"
        out += file.body
        if !out.hasSuffix("\n") { out += "\n" }
        return out
    }

    // MARK: - [T-soul-frontmatter-one-line] Value escaping
    //
    // The frontmatter is line-oriented YAML: one `key: "value"` per line, and
    // `parse` splits on "\n" to find the closing `---`. A value containing a
    // raw newline therefore breaks the format in two different ways — it
    // truncates the value at the line break, and the remainder is misread as
    // body text (or, worse, as another frontmatter key).
    //
    // So every value is escaped to a SINGLE LINE on write and unescaped on
    // read. This is the same contract as JSON's string escapes, deliberately
    // restricted to the characters that can break a line-oriented file.

    /// Encode `s` so it can never contain a line break or an unescaped quote.
    static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.append(ch)
            }
        }
        return out
    }

    /// Inverse of `escape`. An unrecognised escape (`\q`) is kept verbatim
    /// (backslash + q) rather than dropped, so a value authored by hand in a
    /// text editor survives a read-modify-write unchanged.
    static func unescape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        var i = s.startIndex
        while i < s.endIndex {
            let ch = s[i]
            if ch == "\\", let next = s.index(i, offsetBy: 1, limitedBy: s.endIndex),
               next < s.endIndex {
                let after = s.index(after: i)
                switch s[after] {
                case "n": out += "\n"; i = s.index(after: after); continue
                case "r": out += "\r"; i = s.index(after: after); continue
                case "t": out += "\t"; i = s.index(after: after); continue
                case "\\": out += "\\"; i = s.index(after: after); continue
                case "\"": out += "\""; i = s.index(after: after); continue
                default: break
                }
            }
            out.append(ch)
            i = s.index(after: i)
        }
        return out
    }
}

/// [T-soul-no-limit] One named personality: a Soul document plus the stable
/// id a session binds to.
///
/// `id` is what persists. It is NOT an index into an array and NOT derived
/// from `name`, so renaming a persona never breaks a session that already
/// picked it, and a persona deleted on one screen cannot silently re-bind
/// another persona's sessions to the wrong identity.
struct SoulPersona: Identifiable, Equatable {
    /// The id of the persona that predates multi-persona: the one stored in
    /// SOUL.md, and the one the iCloud `SoulV2` record `recordId="soul"`
    /// already carries. It is fixed forever — an install upgrading from a
    /// single-SOUL build must find its personality here, unchanged, and the
    /// sync layer must keep recognising it.
    static let legacyId = "soul"

    var id: String
    var metadata: SoulMetadata
    var body: String

    var name: String { metadata.name }
    /// What every UI surface shows: the persona's own icon, or the sparkle.
    var displayIcon: String { metadata.displayIcon }
    var isLegacyDefault: Bool { id == Self.legacyId }

    /// Display name that is never empty — a persona with a blank `name` would
    /// otherwise render as a zero-width row in a picker.
    var displayName: String {
        let n = metadata.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? SoulMetadata.default.name : n
    }

    var file: SoulFile {
        get { SoulFile(metadata: metadata, body: body) }
        set { metadata = newValue.metadata; body = newValue.body }
    }

    init(id: String, metadata: SoulMetadata, body: String) {
        self.id = id
        self.metadata = metadata
        self.body = body
    }

    init(id: String, file: SoulFile) {
        self.init(id: id, metadata: file.metadata, body: file.body)
    }
}

// MARK: - [T-soul-multi-persona] The persona collection
//
// Storage shape, and why:
//
//   <memory>/SOUL.md                 the DEFAULT persona. Untouched in
//                                    format and location, because it is what
//                                    the pre-multi-persona build wrote, what
//                                    `minis-config soul.*` edits, what the
//                                    backup exporter/importer already carries,
//                                    and what iCloud syncs as
//                                    SoulV2 recordId="soul".
//   <memory>/SOUL.icon.png           its icon sidecar (existing).
//   <memory>/souls/<id>.md           every ADDITIONAL persona, same frontmatter
//                                    + body format.
//   <memory>/souls/<id>.icon.png     its icon sidecar.
//   <memory>/souls/index.json        { defaultId, order } — which persona is
//                                    the default and the display order.
//
// SYNC SCOPE, stated plainly because it is a real limitation: only the
// default persona travels over iCloud (SoulV2 recordId "soul", as before).
// Additional personas are LOCAL. Shipping them would mean either a new
// CloudKit record type (a schema change every existing peer would have to
// understand, and which an OLD peer would read as "no such type" — i.e. it
// would keep working but silently not receive them) or stuffing N documents
// into the one `contentMarkdown` field, which would break the single-document
// contract old peers rely on and corrupt the LWW comparison. Both are worse
// than "local, and honestly labelled local"; a persona that claims to be
// synced and isn't is the one failure mode that must never ship. They ARE
// included in local backup/restore, which is the reliable local path.
enum SoulPersonaStore {

    private static let logger = AppLogger(category: "Soul")

    /// Directory holding every non-default persona. Lives beside SOUL.md so
    /// one copy call (`exportMemory`) carries the whole collection.
    static var directoryURL: URL {
        AIChatViewModel.minisMemoryPersistentDir
            .appendingPathComponent("souls", isDirectory: true)
    }

    static var indexURL: URL {
        directoryURL.appendingPathComponent("index.json")
    }

    /// The persisted bits that are not derivable from the files themselves.
    struct Index: Codable {
        var defaultId: String = SoulPersona.legacyId
        var order: [String] = [SoulPersona.legacyId]
    }

    // MARK: Read

    /// Every persona, default first then `Index.order`, then any file the index
    /// does not know about (a persona synced in by backup, or written before
    /// the index was updated) appended so nothing is ever hidden.
    ///
    /// The legacy persona ALWAYS comes back: if SOUL.md is missing it is
    /// synthesised from `.default` metadata, which is exactly what a fresh
    /// install should show — one persona, named Minis.
    static func loadAll() -> [SoulPersona] {
        let fm = FileManager.default
        var personas: [SoulPersona] = []

        let legacyFile = SoulStore.load() ?? SoulFile(metadata: .default, body: "")
        personas.append(SoulPersona(id: SoulPersona.legacyId, file: legacyFile))

        let names = (try? fm.contentsOfDirectory(atPath: directoryURL.path)) ?? []
        for name in names where name.hasSuffix(".md") {
            let id = String(name.dropLast(3))
            guard !id.isEmpty, id != SoulPersona.legacyId else { continue }
            let url = directoryURL.appendingPathComponent(name)
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .utf8) else { continue }
            var file = SoulMDParser.parse(text)
            file.metadata.icon = SoulStore.resolveIconForRead(file.metadata.icon, personaId: id)
            personas.append(SoulPersona(id: id, file: file))
        }

        let index = loadIndex()
        let rank = Dictionary(uniqueKeysWithValues: index.order.enumerated().map { ($1, $0) })
        return personas.sorted { a, b in
            if a.isLegacyDefault != b.isLegacyDefault { return a.isLegacyDefault }
            let ra = rank[a.id] ?? Int.max
            let rb = rank[b.id] ?? Int.max
            if ra != rb { return ra < rb }
            return a.id < b.id
        }
    }

    static func loadIndex() -> Index {
        guard let data = try? Data(contentsOf: indexURL),
              let idx = try? JSONDecoder().decode(Index.self, from: data) else {
            return Index()
        }
        var out = idx
        // A default that no longer exists would make every lookup silently
        // fall back and every "Set as default" write do nothing.
        if out.defaultId.isEmpty { out.defaultId = SoulPersona.legacyId }
        if !out.order.contains(out.defaultId) { out.order.insert(out.defaultId, at: 0) }
        return out
    }

    static func saveIndex(_ index: Index) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(index) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    /// The id used whenever a session has no binding, or has a binding to a
    /// persona that no longer exists.
    static func defaultId() -> String {
        let idx = loadIndex()
        let all = loadAll()
        if all.contains(where: { $0.id == idx.defaultId }) { return idx.defaultId }
        // The recorded default is gone (deleted, or a backup restored onto a
        // device that never had it). Fall back to the legacy persona, which by
        // construction always exists.
        return SoulPersona.legacyId
    }

    /// Resolve a possibly-nil, possibly-stale id to a persona that exists.
    ///
    /// This is the ONLY place the "nil / deleted id → default" rule lives, so
    /// a session bound to a persona the user deleted keeps working instead of
    /// rendering an empty prompt or trapping on a nil lookup.
    static func resolved(id: String?) -> SoulPersona {
        guard let id, !id.isEmpty else { return persona(id: defaultId()) ?? fallback }
        return persona(id: id) ?? persona(id: defaultId()) ?? fallback
    }

    static func persona(id: String) -> SoulPersona? {
        loadAll().first { $0.id == id }
    }

    /// Last-resort persona. Only reachable if the memory directory itself is
    /// unreadable, in which case the system prompt still needs *something*.
    private static var fallback: SoulPersona {
        SoulPersona(id: SoulPersona.legacyId, file: SoulFile(metadata: .default, body: ""))
    }

    // MARK: Mutate

    /// Create a new persona with a fresh stable id. Names do not have to be
    /// unique — two "Work" personas are allowed and are told apart by their
    /// (unique-prefixed) name in the list only after the user renames one, so
    /// the new one is given a distinct starting name instead.
    @discardableResult
    static func add(named name: String) -> SoulPersona {
        let all = loadAll()
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = base.isEmpty ? nextUntitledName(among: all) : base
        var metadata = SoulMetadata.default
        metadata.name = display
        let persona = SoulPersona(id: newId(), metadata: metadata, body: "")
        save(persona)
        var index = loadIndex()
        index.order.append(persona.id)
        saveIndex(index)
        return persona
    }

    private static func nextUntitledName(among all: [SoulPersona]) -> String {
        let used = Set(all.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) })
        let base = AppLocalized("New Persona")
        if !used.contains(base) { return base }
        var n = 2
        while used.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    private static func newId() -> String {
        // Short but collision-free enough for a handful of personas, and
        // readable in a filename / a debug dump. Not a bare UUID so the file
        // listing stays legible.
        "p-" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
    }

    /// Persist one persona. The legacy persona goes through `SoulStore.save`,
    /// which is what marks the SoulV2 record dirty — additional personas must
    /// NOT take that path, or they would enqueue a dirty flag for a record
    /// that does not carry them.
    ///
    /// Prefer `write(_:)` when the caller can show a reason; this Bool form
    /// only logs.
    @discardableResult
    static func save(_ persona: SoulPersona) -> Bool {
        do {
            try write(persona)
            return true
        } catch {
            logger.error("[Soul] failed to save persona \(persona.id): \(error.localizedDescription)")
            return false
        }
    }

    /// Throwing form of `save(_:)` — same storage rules, but the failure
    /// reaches the caller so the Settings page can show WHY the write failed
    /// instead of a bare "Save failed".
    static func write(_ persona: SoulPersona) throws {
        guard !persona.id.isEmpty else { throw SoulPersonaError.emptyId }
        if persona.isLegacyDefault {
            try SoulStore.save(persona.file)
            return
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        } catch {
            throw SoulPersonaError.directoryFailed(error.localizedDescription)
        }
        // A data-URI icon is moved out of the frontmatter into a sidecar PNG
        // (see `SoulStore.persistIconSidecar`), so the .md stays text-sized.
        var onDisk = persona
        onDisk.metadata.icon = SoulStore.persistIconSidecar(persona.metadata.icon,
                                                            personaId: persona.id)
        let url = directoryURL.appendingPathComponent("\(persona.id).md")
        do {
            try SoulMDParser.serialize(onDisk.file).data(using: .utf8)?.write(to: url, options: .atomic)
        } catch {
            throw SoulPersonaError.writeFailed(persona.id, error.localizedDescription)
        }
        var index = loadIndex()
        if !index.order.contains(persona.id) { index.order.append(persona.id) }
        if index.defaultId.isEmpty { index.defaultId = SoulPersona.legacyId }
        saveIndex(index)
    }

    /// Make `id` the default persona. No-op when it does not exist.
    static func setDefault(id: String) {
        guard persona(id: id) != nil else { return }
        var index = loadIndex()
        index.defaultId = id
        if !index.order.contains(id) { index.order.append(id) }
        saveIndex(index)
    }

    /// Rename a persona. `name` is trimmed; an empty result is refused so a
    /// persona can never end up with no label at all.
    @discardableResult
    static func rename(id: String, to name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var persona = persona(id: id) else { return false }
        persona.metadata.name = trimmed
        return save(persona)
    }

    /// Delete a persona, refusing to remove the last one.
    ///
    /// "At least one persona must remain" is enforced here rather than by
    /// disabling the UI button, so every caller (UI, minis-config, a future
    /// sync path) gets the same guarantee. Deleting the default first moves
    /// the default to a surviving persona.
    @discardableResult
    static func delete(id: String) -> Bool {
        let all = loadAll()
        guard let victim = all.first(where: { $0.id == id }) else { return false }
        // The legacy persona cannot be deleted as a FILE (it is SOUL.md, and
        // old builds / sync / minis-config all expect it to exist); deleting
        // it means resetting it to the default content.
        if victim.isLegacyDefault {
            guard all.count > 1 else { return false }
            let reset = SoulMDParser.parse(SoulStore.defaultContent)
            try? SoulStore.save(reset)
        } else {
            guard all.count > 1 else { return false }
            let fm = FileManager.default
            try? fm.removeItem(at: directoryURL.appendingPathComponent("\(id).md"))
            try? fm.removeItem(at: directoryURL.appendingPathComponent(SoulIconImage.sidecarName(for: id)))
        }
        var index = loadIndex()
        index.order.removeAll { $0 == id }
        if index.defaultId == id {
            index.defaultId = all.first(where: { $0.id != id })?.id ?? SoulPersona.legacyId
        }
        saveIndex(index)
        return true
    }

    /// Number of personas. Used by callers that need to know whether a delete
    /// is legal before offering it.
    static func count() -> Int { loadAll().count }
}

/// Why a persona write failed. `LocalizedError` so `error.localizedDescription`
/// is a sentence the Settings page can put under the Save button.
enum SoulPersonaError: LocalizedError {
    case emptyId
    case directoryFailed(String)
    case writeFailed(String, String)

    var errorDescription: String? {
        switch self {
        case .emptyId:
            return "The persona has no id."
        case .directoryFailed(let reason):
            return "Could not create the personas folder: \(reason)"
        case .writeFailed(let id, let reason):
            return "Could not write persona \(id): \(reason)"
        }
    }
}

/// Filesystem helpers for SOUL.md. The file lives in the same memory
/// directory as GLOBAL.md and daily logs.
enum SoulStore {

    static var fileURL: URL {
        AIChatViewModel.minisMemoryPersistentDir.appendingPathComponent("SOUL.md")
    }

    // MARK: - [T-soul-icon-sidecar] Icon sidecar file
    //
    // A picked avatar is ~20 KB of base64. Held inline in the frontmatter it
    // made SOUL.md a ~20 KB file whose bulk is one unreadable line, which is a
    // problem in three separate places: anything that reads the file as text
    // (a misread by minis-config, a debug dump, a diff) drags the payload with
    // it; the whole blob rides every `contentMarkdown` sync record; and a
    // user opening SOUL.md in the file browser sees noise instead of their
    // persona.
    //
    // So the BYTES live in `SOUL.icon.png` beside SOUL.md, and the frontmatter
    // holds the filename. In memory `SoulMetadata.icon` still carries the data
    // URI exactly as before — every consumer (SoulIconView, minis-config's
    // `<image>` summary, the Settings picker) is unchanged. The split happens
    // only at the disk boundary: `load()` folds the sidecar back in,
    // `save()` writes it out.

    /// `SystemPromptBuilder` owns the other `Soul`-category logger in this
    /// file; SoulStore needs its own since that one is private to that type.
    private static let iconLogger = AppLogger(category: "Soul")

    /// URL of the PNG sidecar holding the icon bytes.
    ///
    /// [T-soul-multi-persona] The legacy persona's sidecar sits next to
    /// SOUL.md (unchanged — old builds, backup and sync all expect it
    /// there); every other persona's sits in `souls/` beside its own `.md`.
    static var iconFileURL: URL {
        iconFileURL(for: SoulPersona.legacyId)
    }

    static func iconFileURL(for personaId: String) -> URL {
        if personaId == SoulPersona.legacyId {
            return AIChatViewModel.minisMemoryPersistentDir
                .appendingPathComponent(SoulIconImage.sidecarName)
        }
        return SoulPersonaStore.directoryURL
            .appendingPathComponent(SoulIconImage.sidecarName(for: personaId))
    }

    /// Resolve a parsed-from-disk `icon:` value into the in-memory form.
    ///
    /// Handles all three shapes a file can legitimately hold:
    ///   - the sidecar filename  → read the PNG, return a data URI
    ///   - an inline data URI    → return as-is (a file written by a build
    ///                             predating this change, or synced from one)
    ///   - an emoji / empty      → return as-is
    ///
    /// A sidecar reference whose file is missing resolves to "" rather than
    /// leaving a dangling filename in `icon`: `displayIcon` then falls back to
    /// the sparkle, which is the same thing the user would see if the icon had
    /// never been set. Returning the raw filename instead would make
    /// `iconIsImage` false and render the literal text "SOUL.icon.png" in the
    /// chat header.
    static func resolveIconForRead(_ raw: String, personaId: String = SoulPersona.legacyId) -> String {
        guard SoulIconImage.isSidecarRef(raw) else { return raw }
        guard let data = try? Data(contentsOf: iconFileURL(for: personaId)),
              !data.isEmpty else { return "" }
        return SoulIconImage.dataURI(fromPNG: data)
    }

    /// Write (or clear) the sidecar to match `icon`, and return the value that
    /// should go into the frontmatter.
    ///
    /// Failing to write the PNG returns the data URI unchanged, so the icon
    /// falls back to being stored inline rather than being lost. A disk error
    /// here is not a reason to drop the user's avatar.
    static func persistIconSidecar(_ icon: String,
                                   personaId: String = SoulPersona.legacyId) -> String {
        let fm = FileManager.default
        let target = iconFileURL(for: personaId)
        guard SoulIconImage.isDataURI(icon) else {
            // Emoji, empty, or already a sidecar ref: no image bytes to keep.
            // Remove a stale sidecar so clearing the icon doesn't leave an
            // orphan file that backup and sync would keep carrying around.
            if !SoulIconImage.isSidecarRef(icon) {
                try? fm.removeItem(at: target)
            }
            return icon
        }
        guard let png = SoulIconImage.pngData(from: icon) else { return icon }
        try? fm.createDirectory(at: target.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        do {
            try png.write(to: target, options: .atomic)
            return SoulIconImage.sidecarName(for: personaId)
        } catch {
            iconLogger.error("[Soul] failed to write icon sidecar: \(error.localizedDescription)")
            return icon
        }
    }

    /// Re-inline a sidecar reference for transports that carry ONE text blob.
    ///
    /// iCloud sync keeps shipping the icon as base64 inside `contentMarkdown`
    /// (deliberate: no schema change, and a build predating the sidecar still
    /// receives a working icon). This turns the on-disk form into that wire
    /// form. Callers that write files, not records, must NOT use this.
    static func serializedForWire(_ file: SoulFile) -> String {
        var f = file
        f.metadata.icon = resolveIconForRead(f.metadata.icon)
        return SoulMDParser.serialize(f)
    }

    // MARK: - Body length [T-soul-no-limit]
    //
    // THERE IS NO LIMIT on the personality body. Not a token cap, not a
    // character cap, not a byte cap — no write surface refuses content and no
    // read surface drops any of it.
    //
    // The cap used to be 2000 tokens, enforced at three places: the Settings
    // Save button (disabled), the `minis-config set soul.body` writer
    // (rejected), and `SystemPromptBuilder.identitySection()` (fell back to an
    // identity-only prompt). Each of those failed the user differently and
    // none of them honestly: the first two refused to store what the user
    // wrote, and the third silently shipped a prompt WITHOUT their persona
    // while the Settings page still showed it as saved — the agent just
    // stopped having a personality with no error anywhere. A persona is the
    // one piece of the app the user authors in full; truncating or dropping it
    // is never an acceptable failure mode. If it is long, it costs context —
    // that is the user's call to make, and the count below is there so they
    // can make it informed.
    //
    // What remains is a COUNT and a NON-BLOCKING hint; see
    // `bodyTokenSoftHintThreshold`.
    //
    // Counting rules — see `tokenCount(_:)`:
    //   - Each CJK glyph or CJK punctuation mark = 1 token
    //   - Each whitespace-delimited Latin / Cyrillic / etc. run = 1 token
    //   - Mixed text adds both kinds together
    //
    // So "hello AB CD" with two CJK glyphs counts as 1 (hello) + 4 (A B C D) = 5.

    /// Advisory only. Above this count the Settings page shows an amber note
    /// that a long persona consumes context; Save stays enabled, minis-config
    /// accepts the write, and the prompt carries the body in full.
    static let bodyTokenSoftHintThreshold = 2000

    /// Count tokens in [body] under the unified rule. Empty / whitespace
    /// returns 0. CJK glyphs/punctuation count one-per-character; non-CJK
    /// text counts one-per-whitespace-delimited-word.
    static func tokenCount(_ body: String) -> Int {
        var count = 0
        var inWord = false
        for scalar in body.unicodeScalars {
            if isCJKScalar(scalar) || isCJKPunctuationScalar(scalar) {
                // Close any open Latin word, then count the CJK glyph itself.
                if inWord { count += 1; inWord = false }
                count += 1
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if inWord { count += 1; inWord = false }
            } else {
                inWord = true
            }
        }
        if inWord { count += 1 }
        return count
    }

    /// True when the body is long enough to be worth mentioning to the user.
    /// Never used to gate a write or to trim a read.
    static func isLongBody(_ body: String) -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return tokenCount(trimmed) > bodyTokenSoftHintThreshold
    }

    /// CJK punctuation that the user perceives as a character — full-width
    /// comma, period, brackets, etc. Counted alongside CJK glyphs so a
    /// 100-glyph Chinese paragraph with 10 commas reports as 110, matching
    /// what a user counts visually.
    private static func isCJKPunctuationScalar(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        // CJK Symbols and Punctuation: 、。「」『』〈〉《》…
        if (0x3000...0x303F).contains(v) { return true }
        // Halfwidth and Fullwidth Forms: ,.!?:;()… (full-width)
        if (0xFF00...0xFFEF).contains(v) { return true }
        return false
    }

    /// True if [scalar] belongs to any of the CJK Unified Ideograph or
    /// Kana / Hangul ranges. Covers Chinese (Simplified + Traditional),
    /// Japanese (Hiragana + Katakana + Kanji shared with CJK Unified),
    /// and Korean (Hangul Syllables + Jamo). Wider than just U+4E00–U+9FFF
    /// so CJK-Ext-A/B/C/… and Hangul also count toward the ratio.
    private static func isCJKScalar(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        // CJK Unified Ideographs + Ext A
        if (0x4E00...0x9FFF).contains(v) { return true }
        if (0x3400...0x4DBF).contains(v) { return true }
        // CJK Unified Ideographs Ext B, C/D/E/F, G/H
        if (0x20000...0x2A6DF).contains(v) { return true }
        if (0x2A700...0x2EBEF).contains(v) { return true }
        if (0x30000...0x323AF).contains(v) { return true }
        // Hiragana, Katakana, Katakana Phonetic Extensions
        if (0x3040...0x309F).contains(v) { return true }
        if (0x30A0...0x30FF).contains(v) { return true }
        if (0x31F0...0x31FF).contains(v) { return true }
        // Hangul Syllables, Jamo, Compatibility Jamo
        if (0xAC00...0xD7AF).contains(v) { return true }
        if (0x1100...0x11FF).contains(v) { return true }
        if (0x3130...0x318F).contains(v) { return true }
        return false
    }

    /// The verbatim default file content used both for auto-create on first
    /// run and for the "Restore Default" button in Settings.
    ///
    /// IMPORTANT: the body contains ONLY personality / character / voice
    /// guidance. It must NOT contain the "You are <name>, …" identity
    /// sentence — that boilerplate is owned by `SystemPromptBuilder` and
    /// stitched in around the body at prompt-build time. Mixing identity
    /// boilerplate into the body would:
    ///   (a) expose internal prompt structure to users in the Settings
    ///       Personality editor, and
    ///   (b) double-up "You are X" lines whenever the template-rendered
    ///       prompt also produces one.
    ///
    /// Defaults intentionally ship with NO personality body so the
    /// agent runs with vanilla behaviour out of the box and users decide
    /// what voice / tone to add themselves. Only the frontmatter (name /
    /// style / lang) is seeded.
    static let defaultContent: String = """
    ---
    name: "Minis"
    style: ""
    lang: "auto"
    ---

    """

    /// Create SOUL.md with default content if it does not already exist.
    /// Safe to call on every launch — never overwrites existing content.
    static func ensureExists() {
        let url = fileURL
        let fm = FileManager.default
        guard !fm.fileExists(atPath: url.path) else { return }
        // Parent dir is created earlier by registerFileProviderDomain;
        // defensive createDirectory here in case ensureExists is invoked
        // from a code path that runs before that.
        try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        try? defaultContent.data(using: .utf8)?.write(to: url, options: .atomic)
    }

    /// Read + parse the current SOUL.md. Returns nil when the file does
    /// not exist or is unreadable. An empty file parses to default-meta +
    /// empty body, which callers may want to treat as missing.
    static func load() -> SoulFile? {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let str = String(data: data, encoding: .utf8) else { return nil }
        var file = SoulMDParser.parse(str)
        // [T-soul-icon-sidecar] Frontmatter may name the PNG sidecar; every
        // consumer expects `icon` to be a data URI (or an emoji), so resolve
        // it here at the single disk-read boundary.
        file.metadata.icon = resolveIconForRead(file.metadata.icon)
        return file
    }

    /// Best-effort cached metadata for synchronous call sites that cannot
    /// re-read the file (e.g. cell builders running off the main thread).
    /// Refreshed after every Settings save via `notifyChanged()`.
    @MainActor
    static var cachedMetadata: SoulMetadata = .default

    /// Re-read SOUL.md into `cachedMetadata` and post a notification so
    /// observers (chat bubble header, prompt builder, etc.) can refresh.
    @MainActor
    static func refreshCache() {
        if let file = load() {
            cachedMetadata = file.metadata
        } else {
            cachedMetadata = .default
        }
        NotificationCenter.default.post(name: .soulMdChanged, object: nil)
    }

    /// Persist a SoulFile back to disk and refresh the cache.
    @MainActor
    static func save(_ file: SoulFile) throws {
        let url = fileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        // [T-soul-icon-sidecar] Write the image bytes to SOUL.icon.png and put
        // only the filename in the frontmatter. `cachedMetadata` keeps the
        // resolved data URI so in-memory consumers are unaffected.
        var onDisk = file
        onDisk.metadata.icon = persistIconSidecar(file.metadata.icon)
        let text = SoulMDParser.serialize(onDisk)
        try text.data(using: .utf8)?.write(to: url, options: .atomic)
        cachedMetadata = file.metadata
        NotificationCenter.default.post(name: .soulMdChanged, object: nil)
        // Notify the V2 sync layer so SOUL.md changes propagate to the
        // user's other devices. SoulStore is a singleton record on
        // iCloud (recordId "soul"); the hydrator reads SOUL.md from
        // disk when building the outbound portable, so the only thing
        // we need to do here is enqueue it as dirty.
        Task { await ChatStore.shared.markDirty(recordType: "SoulV2", recordId: "soul") }
    }

    /// Apply an inbound SOUL.md from iCloud without re-marking it dirty.
    /// Used by the V2 sync hydrator's merger path. LWW-by-mtime is
    /// applied here so a stale remote write doesn't clobber a newer
    /// local file (the cloud record's updatedAt is the authority, not
    /// our local file mtime).
    @MainActor
    static func applyRemoteContent(_ markdown: String, remoteUpdatedAt: Date) {
        let url = fileURL
        let fm = FileManager.default
        // Compare local file mtime against the remote updatedAt; skip
        // the write if local is strictly newer (peer's record reflects
        // an older snapshot).
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let localMtime = attrs[.modificationDate] as? Date,
           localMtime > remoteUpdatedAt {
            return
        }
        // [T-icloud-local-edit-clobber] Content-equality short circuit: an
        // echo of what we already have must not rewrite the file (rewriting
        // refreshes the LWW clock and fires soulMdChanged for nothing).
        //
        // [T-soul-icon-sidecar] Compare in WIRE form, not against the raw
        // file. On disk the icon is now the sidecar FILENAME while the inbound
        // record carries the base64 — a byte comparison of those two never
        // matches, so every echo would rewrite the file and re-fire
        // soulMdChanged, exactly what this guard exists to prevent.
        if let localFile = load(), serializedForWire(localFile) == markdown {
            return
        }
        // Reject a remote default-seed payload when the local file is
        // already customized. The matching buildSoul guard prevents
        // healthy peers from pushing default seeds, but a record that
        // landed in iCloud before the buildSoul guard existed (or that
        // came from a downgraded device) would otherwise wipe out a
        // customized local SOUL.md via LWW.
        // [T-soul-icon-sidecar] `defaultContent` has no icon line, so a local
        // file that differs ONLY by its sidecar reference must still count as
        // customized here. Comparing the wire form keeps that true.
        if markdown == defaultContent,
           let localFile = load(),
           serializedForWire(localFile) != defaultContent {
            return
        }
        try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        // [T-soul-icon-sidecar] A peer ships the icon as base64 inside this
        // text (the wire format is deliberately unchanged, so a build
        // predating the sidecar still receives a working icon). Writing it
        // verbatim would silently restore the ~20 KB SOUL.md this change
        // exists to remove, so normalize inbound content the same way a local
        // save does: bytes to the sidecar, filename in the frontmatter.
        var inbound = SoulMDParser.parse(markdown)
        let resolvedIcon = resolveIconForRead(inbound.metadata.icon)
        inbound.metadata.icon = persistIconSidecar(resolvedIcon)
        let textToWrite = SoulMDParser.serialize(inbound)
        try? textToWrite.data(using: .utf8)?.write(to: url, options: .atomic)
        // Stamp the file's mtime to match the remote updatedAt so the
        // local mtime comparison stays meaningful across round-trips.
        try? fm.setAttributes([.modificationDate: remoteUpdatedAt],
                              ofItemAtPath: url.path)
        // Cache the RESOLVED icon, not the filename now on disk.
        var cached = inbound.metadata
        cached.icon = resolvedIcon
        cachedMetadata = cached
        NotificationCenter.default.post(name: .soulMdChanged, object: nil)
    }
}

extension Notification.Name {
    /// Posted on the main thread whenever SOUL.md has been (re-)written
    /// via SoulStore. Listeners refresh derived UI state.
    static let soulMdChanged = Notification.Name("MinisSoulMdChanged")
}

// MARK: - System prompt composition

enum SystemPromptBuilder {

    /// The identity sentence template. `{name}` is substituted from the
    /// SOUL metadata. This wording is owned by the app — users never see
    /// it in the Personality editor, and it's stable so model-side
    /// expectations ("Minis, capable AI assistant, iSH Linux shell")
    /// stay intact regardless of what the user writes in SOUL.md.
    ///
    /// IMPORTANT: keep this sentence in sync with the original literal
    /// that lived in `baseSystemPrompt` before SOUL.md existed. Wording
    /// changes here affect every chat.
    private static let identityTemplate =
        "You are {name}, a capable AI assistant running on an iOS device with a fully functional iSH Linux shell (Alpine Linux, aarch64). "

    /// Render the identity sentence (template + name) and optionally
    /// append the user-authored personality body from SOUL.md.
    ///
    /// Two distinct trailing-whitespace contracts so the next concatenated
    /// sentence in `baseSystemPrompt` glues correctly:
    ///   - No personality body → identity sentence with its original
    ///     single trailing space (byte-identical to the pre-SOUL prompt).
    ///   - With personality body → identity sentence + blank line +
    ///     "Personality:" block + blank line, so the runtime-guidance
    ///     sentence starts a fresh paragraph.
    ///
    /// Returned format (when SOUL body is present):
    ///
    ///     You are <name>, a capable AI assistant running on an iOS device …
    ///
    ///     Personality (from SOUL.md — your character and voice; defer to
    ///     the user's latest message when it conflicts with anything here):
    ///     <body>
    ///
    /// `personaId` is the persona the CURRENT session is bound to (nil =
    /// "not chosen yet"). It is resolved, not trusted: a stale or deleted
    /// id falls back to the default persona, so a chat opened after its
    /// persona was deleted still gets a personality instead of an empty
    /// one. [T-soul-multi-persona]
    ///
    /// We never substitute a default body into the prompt — the identity
    /// sentence alone is the safe fallback when SOUL.md is missing or
    /// empty, matching pre-SOUL behavior.
    static func identitySection(personaId: String? = nil) -> String {
        let persona = SoulPersonaStore.resolved(id: personaId)
        // Optional only so the "no body" branches below stay byte-identical
        // to the single-persona behaviour they replaced.
        let file: SoulFile? = persona.file
        let name: String = {
            let n = (file?.metadata.name ?? SoulMetadata.default.name)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return n.isEmpty ? "Minis" : n
        }()
        let style: String = (file?.metadata.style ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let identity = identityTemplate.replacingOccurrences(of: "{name}", with: name)
        let identityTrimmed = identity.trimmingCharacters(in: .whitespaces)

        // [T-soul-hint] Fixed hint telling the model how SOUL fields can be
        // changed. Always appended (with or without a personality body) so
        // the model never says "I can't change my personality". This hint
        // is system-owned text and is NOT counted against the user-facing
        // SOUL body size hint (there is no longer a hard limit — see
        // [T-soul-no-limit]).
        let soulEditHint =
            "---\n" +
            "SOUL.md fields (name / icon / style / lang / body) can be edited two ways:\n" +
            "1. Tool: call `minis-config` to propose changes (user must approve).\n" +
            "2. UI: ask the user to go to Settings → Soul to edit directly.\n" +
            "Pick whichever the user finds easier in context. Do not say you cannot change your personality."

        // [T-soul-style-injection 2026-05-18] The `style` frontmatter field
        // (response voice / tone / formatting preference, e.g. a row of
        // emojis or "concise, no markdown") was parsed and shown in the UI
        // but never reached the model — only the Markdown body was injected.
        // Render it as its own labeled paragraph so the model treats it as
        // a hard constraint on response style rather than free-form context.
        func styleBlock(_ s: String) -> String {
            guard !s.isEmpty else { return "" }
            // [T-agent-prompt-consistency-pass] Language priority made explicit:
            // the base prompt's "reply in the language matching the user's input"
            // rule is the generic default; a user-authored style that prescribes
            // a reply language is a more specific user preference and wins.
            return "\n\nResponse style (from SOUL.md `style` — apply to every reply unless the user explicitly asks otherwise; if it prescribes a reply language, it overrides the default match-the-user's-language rule):\n\(s)"
        }

        guard let body = file?.body else {
            return identityTrimmed + styleBlock(style) + "\n\n" + soulEditHint + "\n\n"
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return identityTrimmed + styleBlock(style) + "\n\n" + soulEditHint + "\n\n"
        }

        // [T-soul-no-limit] There used to be a length gate here: an over-limit
        // body was silently replaced by identity-only, so the user's
        // personality vanished from the prompt with no error anywhere. The
        // cap is gone (UI no longer disables Save, `minis-config` no longer
        // rejects, and this fallback is gone). The body is injected verbatim
        // however long it is; `SoulStore.isLongBody` only drives a soft,
        // non-blocking hint in the editor.

        let personality = scrubInjections(trimmed)

        // Strip the trailing space we'd otherwise leave hanging at the
        // end of the first paragraph when a personality block follows.
        return identityTrimmed
            + "\n\nPersonality (from SOUL.md — your character and voice; defer to the user's latest message when it conflicts with anything here):\n"
            + personality
            + styleBlock(style)
            + "\n\n"
            + soulEditHint
            + "\n\n"
    }

    /// Drop lines that look like an attempt to subvert the system prompt.
    /// Conservative regex — matches "ignore previous instructions" and the
    /// usual variants ("disregard prior", "forget previous", etc.). Casts
    /// a wide net on purpose; SOUL.md is user-authored personality, not a
    /// place for instructions to the model anyway.
    private static func scrubInjections(_ s: String) -> String {
        let patterns: [String] = [
            #"(?i)ignore.{0,30}previous.{0,30}instructions?"#,
            #"(?i)disregard.{0,30}(previous|prior).{0,30}instructions?"#,
            #"(?i)forget.{0,30}(previous|prior).{0,30}instructions?"#,
        ]
        var lines = s.components(separatedBy: "\n")
        lines = lines.filter { line in
            for p in patterns {
                if line.range(of: p, options: .regularExpression) != nil {
                    return false
                }
            }
            return true
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Reusable SwiftUI text view

/// Renders the current SOUL.md `name` (falling back to "Minis") and
/// auto-refreshes whenever SoulStore posts `.soulMdChanged`. Use this in
/// any place that previously hard-coded "Minis" as a label.
@MainActor
struct AssistantSoulName: View {
    @State private var name: String = SoulStore.cachedMetadata.name.isEmpty
        ? "Minis" : SoulStore.cachedMetadata.name
    var body: some View {
        Text(name)
            .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
                let n = SoulStore.cachedMetadata.name
                name = n.isEmpty ? "Minis" : n
            }
    }
}
