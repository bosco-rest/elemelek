import Foundation

/// Sanitizes untrusted remote filenames (e.g. Matrix attachment names) so saving them into a cache or temp
/// directory can never traverse outside that directory.
public enum SafeFilename {
    public static func sanitize(_ raw: String, fallback: String = "file") -> String {
        // Take only the last component across both POSIX and Windows path separators.
        let last = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        // Strip NUL and control characters.
        let cleaned = String(last.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip leading dots so ".", "..", and hidden dotfiles cannot sneak through.
        let noLeadingDots = String(cleaned.drop(while: { $0 == "." }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !noLeadingDots.isEmpty else { return fallback }
        if noLeadingDots.count <= 200 { return noLeadingDots }
        let ns = noLeadingDots as NSString
        let ext = ns.pathExtension
        if !ext.isEmpty, ext.count <= 20 {
            let stem = String(ns.deletingPathExtension.prefix(200 - ext.count - 1))
            return stem.isEmpty ? fallback : "\(stem).\(ext)"
        }
        return String(noLeadingDots.prefix(200))
    }

    /// Returns a file URL guaranteed to stay inside `directory`, or nil if containment fails.
    public static func containedURL(in directory: URL, prefix: String = "", name: String) -> URL? {
        let safePrefix = prefix.isEmpty ? "" : sanitize(prefix, fallback: "item") + "-"
        let safeName = sanitize(name)
        let dir = directory.standardizedFileURL
        let dest = dir.appendingPathComponent(safePrefix + safeName).standardizedFileURL
        let root = dir.path.hasSuffix("/") ? dir.path : dir.path + "/"
        guard dest.path.hasPrefix(root) else { return nil }
        return dest
    }
}
