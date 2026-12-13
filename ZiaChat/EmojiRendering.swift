import SwiftUI

#if canImport(UIKit)
import UIKit
#endif

// MARK: - Twemoji (simulator fallback)

enum TwemojiLoader {
    private static let cache = NSCache<NSString, UIImage>()

    static func image(for emoji: String, pointSize: CGFloat) async -> UIImage? {
        guard !ZiaDemoMode.isEnabled else { return nil }
        let key = "\(emoji)|\(Int(pointSize))" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let url = twemojiURL(for: emoji) else { return nil }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let source = UIImage(data: data) else { return nil }
            let side = max(pointSize * 1.15, 14)
            let sized = source.resized(to: CGSize(width: side, height: side))
            cache.setObject(sized, forKey: key)
            return sized
        } catch {
            return nil
        }
    }

    private static func twemojiURL(for emoji: String) -> URL? {
        let codepoints = emoji.unicodeScalars
            .filter { $0.value != 0xFE0F }
            .map { String(format: "%x", $0.value) }
            .joined(separator: "-")
        guard !codepoints.isEmpty else { return nil }
        return URL(string: "https://cdn.jsdelivr.net/gh/twitter/twemoji@14.0.2/assets/72x72/\(codepoints).png")
    }
}

private struct TwemojiImage: View {
    let emoji: String
    let size: CGFloat

    @State private var image: UIImage?
    @State private var finishedLoading = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else if finishedLoading {
                Image(systemName: "face.smiling")
                    .font(.system(size: size * 0.8))
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .controlSize(.mini)
            }
        }
        .frame(width: size, height: size)
        .task(id: "\(emoji)-\(size)") {
            finishedLoading = false
            image = await TwemojiLoader.image(for: emoji, pointSize: size)
            finishedLoading = true
        }
    }
}

// MARK: - Shared views

struct EmojiGlyph: View {
    let value: String
    let size: CGFloat

    init(_ value: String, size: CGFloat) {
        self.value = value
        self.size = size
    }

    var body: some View {
        #if targetEnvironment(simulator)
        if ZiaDemoMode.isEnabled {
            nativeGlyph
        } else {
            TwemojiImage(emoji: value, size: size)
        }
        #else
        nativeGlyph
        #endif
    }

    private var nativeGlyph: some View {
        Text(verbatim: value)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .scaleEffect(size / 20)
            .frame(width: size, height: size)
    }
}

struct EmojiAwareText: View {
    let value: String
    let font: Font
    let color: Color
    let mentionableUsers: [CoreUserLite]
    let currentUserName: String?
    let onMentionTap: ((CoreUserLite) -> Void)?

    init(
        _ value: String,
        font: Font,
        color: Color,
        mentionableUsers: [CoreUserLite] = [],
        currentUserName: String? = nil,
        onMentionTap: ((CoreUserLite) -> Void)? = nil
    ) {
        self.value = value
        self.font = font
        self.color = color
        self.mentionableUsers = mentionableUsers
        self.currentUserName = currentUserName
        self.onMentionTap = onMentionTap
    }

    var body: some View {
        #if targetEnvironment(simulator)
        if needsInteractiveRendering {
            Text(attributedValue)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.openURL, mentionOpenURLAction)
        } else {
            SimulatorEmojiText(value: value, font: font, color: color)
        }
        #else
        Text(attributedValue)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.openURL, mentionOpenURLAction)
        #endif
    }

    private var mentionOpenURLAction: OpenURLAction {
        OpenURLAction { url in
            guard url.scheme == "zia-mention",
                  let userId = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?
                    .first(where: { $0.name == "user" })?
                    .value,
                  let user = mentionableUsers.first(where: { $0.id == userId }),
                  let onMentionTap else {
                return .systemAction
            }
            onMentionTap(user)
            return .handled
        }
    }

    private static let mentionRegexCache = NSCache<NSString, NSRegularExpression>()

    /// Texto sin "@" ni indicios de enlace (ver LinkDetection.mayContainLink)
    /// no puede tener menciones ni enlaces: evita el detector y el regex de
    /// menciones en la mayoría de mensajes.
    private static func mayContainRichContent(_ text: String) -> Bool {
        text.contains("@") || LinkDetection.mayContainLink(text) || hasFormatting(text)
    }

    private static func hasFormatting(_ text: String) -> Bool {
        text.contains("*") || text.contains("<u>") || text.contains("`") || text.hasPrefix("Azank · ")
    }

    private static let formatting = try? NSRegularExpression(pattern: #"\*\*([^*\n]+?)\*\*|\*([^*\n]+?)\*|<u>([^<\n]+?)</u>|`([^`\n]+?)`"#)
    private static let record = try? NSRegularExpression(pattern: #"^Azank · (cliente|proyecto|factura) #([0-9]{1,16}) · [^\n]{1,180}$"#)

    private static func applyFormatting(_ result: NSMutableAttributedString) {
        let raw = result.string as NSString
        let all = NSRange(location: 0, length: result.length)
        if let match = record?.firstMatch(in: result.string, range: all) {
            let id = raw.substring(with: match.range(at: 2))
            let path = switch raw.substring(with: match.range(at: 1)) {
            case "cliente": "/dashboard/clients?client=" + id
            case "factura": "/dashboard/invoices?id=" + id
            default: "/dashboard/projects/" + id
            }
            if let url = URL(string: CoreEnvironment.shared.appURL + path) {
                result.addAttributes([.link: url, .font: UIFont.preferredFont(forTextStyle: .headline)], range: all)
            }
            return
        }
        let font = UIFont.preferredFont(forTextStyle: .body)
        for match in (formatting?.matches(in: result.string, range: all) ?? []).reversed() {
            guard let token = (1..<match.numberOfRanges).first(where: { match.range(at: $0).location != NSNotFound }) else { continue }
            let inner = match.range(at: token)
            switch token {
            case 1, 2:
                if let descriptor = font.fontDescriptor.withSymbolicTraits(token == 1 ? .traitBold : .traitItalic) {
                    result.addAttribute(.font, value: UIFont(descriptor: descriptor, size: font.pointSize), range: inner)
                }
            case 3:
                result.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: inner)
            default:
                result.addAttribute(.font, value: UIFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular), range: inner)
            }
            result.deleteCharacters(in: NSRange(location: NSMaxRange(inner), length: NSMaxRange(match.range) - NSMaxRange(inner)))
            result.deleteCharacters(in: NSRange(location: match.range.location, length: inner.location - match.range.location))
        }
    }

    private static func mentionRegex(for names: [String]) -> NSRegularExpression? {
        let key = names.joined(separator: "\u{1}") as NSString
        if let cached = mentionRegexCache.object(forKey: key) { return cached }
        let pattern = "@(\(names.map(NSRegularExpression.escapedPattern).joined(separator: "|")))(?=$|[\\s.,!?;:)])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        mentionRegexCache.setObject(regex, forKey: key)
        return regex
    }

    private var needsInteractiveRendering: Bool {
        if Self.hasFormatting(value) { return true }
        guard Self.mayContainRichContent(value) else { return false }
        if value.range(of: #"(?i)(https?://|www\.)\S+"#, options: .regularExpression) != nil {
            return true
        }
        return mentionableUsers.contains {
            value.localizedCaseInsensitiveContains("@\($0.displayName)")
        }
    }

    private var attributedValue: AttributedString {
        #if canImport(UIKit)
        let baseColor = color == .white ? UIColor.white : UIColor.label
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.preferredFont(forTextStyle: .body),
            .foregroundColor: baseColor
        ]
        guard Self.mayContainRichContent(value) else {
            return (try? AttributedString(
                NSAttributedString(string: value, attributes: baseAttributes),
                including: \.uiKit
            )) ?? AttributedString(value)
        }
        let result = NSMutableAttributedString(string: value, attributes: baseAttributes)
        let fullRange = NSRange(location: 0, length: result.length)

        if LinkDetection.mayContainLink(value) {
            LinkDetection.detector.enumerateMatches(in: value, range: fullRange) { match, _, _ in
                guard let match, let rawURL = match.url else { return }
                let url: URL?
                if rawURL.scheme == nil, rawURL.absoluteString.hasPrefix("www.") {
                    url = URL(string: "https://\(rawURL.absoluteString)")
                } else {
                    url = rawURL
                }
                guard let url else { return }
                result.addAttributes(
                    [
                        .link: url,
                        .foregroundColor: UIColor.systemBlue,
                        .underlineStyle: NSUnderlineStyle.single.rawValue
                    ],
                    range: match.range
                )
            }
        }

        let names = Set(
            mentionableUsers
                .map(\.displayName)
                .filter { !$0.isEmpty }
        )
        .sorted { $0.count > $1.count }

        if !names.isEmpty, value.contains("@") {
            if let regex = Self.mentionRegex(for: names) {
                regex.enumerateMatches(in: value, range: fullRange) { match, _, _ in
                    guard let match else { return }
                    let token = (value as NSString).substring(with: match.range)
                    let mentionedName = String(token.dropFirst())
                    let isCurrentUser = mentionedName.caseInsensitiveCompare(currentUserName ?? "") == .orderedSame
                    var attributes: [NSAttributedString.Key: Any] = [
                        .font: UIFont.preferredFont(forTextStyle: .headline),
                        .foregroundColor: isCurrentUser ? UIColor.white : UIColor.systemBlue,
                        .backgroundColor: isCurrentUser
                            ? UIColor.systemBlue
                            : UIColor.systemBlue.withAlphaComponent(0.12)
                    ]
                    if let user = mentionableUsers.first(where: {
                        $0.displayName.caseInsensitiveCompare(mentionedName) == .orderedSame
                    }) {
                        var components = URLComponents()
                        components.scheme = "zia-mention"
                        components.host = "user"
                        components.queryItems = [URLQueryItem(name: "user", value: user.id)]
                        if let url = components.url {
                            attributes[.link] = url
                        }
                    }
                    result.addAttributes(attributes, range: match.range)
                }
            }
        }

        if Self.hasFormatting(value) { Self.applyFormatting(result) }
        return (try? AttributedString(result, including: \.uiKit)) ?? AttributedString(value)
        #else
        return AttributedString(value)
        #endif
    }
}

#if canImport(UIKit) && targetEnvironment(simulator)
private struct SimulatorEmojiText: UIViewRepresentable {
    let value: String
    let font: Font
    let color: Color

    func makeUIView(context: Context) -> TwemojiTextLabel {
        let label = TwemojiTextLabel()
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    func updateUIView(_ label: TwemojiTextLabel, context: Context) {
        let uiFont = UIFont.preferredFont(forTextStyle: .body)
        let uiColor = color == .white ? UIColor.white : UIColor.label
        label.apply(value: value, font: uiFont, color: uiColor)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TwemojiTextLabel, context: Context) -> CGSize? {
        let width = proposal.width ?? UIScreen.main.bounds.width * 0.7
        return uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
    }
}

private final class TwemojiTextLabel: UILabel {
    private var renderToken = UUID()

    func apply(value: String, font: UIFont, color: UIColor) {
        let token = UUID()
        renderToken = token
        attributedText = Self.plainAttributedString(value, font: font, color: color)

        Task { @MainActor in
            let rendered = await Self.twemojiAttributedString(value, font: font, color: color)
            guard self.renderToken == token else { return }
            self.attributedText = rendered
            self.invalidateIntrinsicContentSize()
        }
    }

    private static func plainAttributedString(_ text: String, font: UIFont, color: UIColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    }

    private static func twemojiAttributedString(_ text: String, font: UIFont, color: UIColor) async -> NSAttributedString {
        let result = NSMutableAttributedString()

        for character in text {
            let string = String(character)
            if character.isEmojiCharacter {
                if let image = await TwemojiLoader.image(for: string, pointSize: font.pointSize) {
                    let attachment = NSTextAttachment()
                    attachment.image = image
                    let side = max(font.pointSize * 1.15, 14)
                    attachment.bounds = CGRect(x: 0, y: font.descender, width: side, height: side)
                    result.append(NSAttributedString(attachment: attachment))
                    continue
                }
            }
            result.append(NSAttributedString(
                string: string,
                attributes: [.font: font, .foregroundColor: color]
            ))
        }

        return result
    }
}
#endif

private extension Character {
    var isEmojiCharacter: Bool {
        unicodeScalars.contains { scalar in
            scalar.properties.isEmojiPresentation || scalar.properties.isEmoji
        }
    }
}

#if canImport(UIKit)
private extension UIImage {
    func resized(to size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = UIScreen.main.scale
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
#endif
