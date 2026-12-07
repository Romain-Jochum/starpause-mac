import AppKit
import StarPauseCore
import SwiftUI

@MainActor
final class TargetIconCache: ObservableObject {
    static let shared = TargetIconCache()

    @Published private var images: [String: NSImage] = [:]
    private var inFlight = Set<String>()

    func appIcon(bundleIdentifier: String) -> NSImage? {
        let key = "app:\(bundleIdentifier)"
        if let cached = images[key] {
            return cached
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            return nil
        }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        images[key] = icon
        return icon
    }

    func websiteIcon(domain: String) -> NSImage? {
        let normalized = RuleTarget.normalizeDomain(domain)
        let key = "web:\(normalized)"
        if let cached = images[key] {
            return cached
        }
        guard !normalized.isEmpty, !inFlight.contains(key) else {
            return nil
        }
        inFlight.insert(key)

        guard let encoded = normalized.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://www.google.com/s2/favicons?domain=\(encoded)&sz=64") else {
            inFlight.remove(key)
            return nil
        }

        Task {
            defer { self.inFlight.remove(key) }
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                if let http = response as? HTTPURLResponse, http.statusCode == 200,
                   let img = NSImage(data: data), img.size.width > 1 {
                    self.images[key] = img
                }
            } catch {
                // Fall back silently to globe icon
            }
        }
        return nil
    }
}

struct TargetIconView: View {
    let target: RuleTarget
    let size: CGFloat

    @ObservedObject private var cache = TargetIconCache.shared

    private var iconShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
    }

    private var shadowRadius: CGFloat {
        size >= 32 ? 3 : 0
    }

    private var shadowY: CGFloat {
        size >= 32 ? 1 : 0
    }

    var body: some View {
        switch target.kind {
        case .app:
            if let img = cache.appIcon(bundleIdentifier: target.identifier) {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .shadow(color: .black.opacity(0.12), radius: shadowRadius, y: shadowY)
            } else {
                fallbackIcon(systemName: "app.fill")
            }

        case .website:
            if let img = cache.websiteIcon(domain: target.identifier) {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .background(.regularMaterial, in: iconShape)
                    .clipShape(iconShape)
                    .overlay(
                        iconShape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.12), radius: shadowRadius, y: shadowY)
            } else {
                fallbackIcon(systemName: "globe")
            }
        }
    }

    private func fallbackIcon(systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.52, weight: .medium))
            .foregroundStyle(Color.accentColor)
            .frame(width: size, height: size)
            .background(.regularMaterial, in: iconShape)
            .overlay(
                iconShape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.12), radius: shadowRadius, y: shadowY)
    }
}
