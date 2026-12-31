import Foundation

/// `url.standardizedFileURL.path`, without Foundation's path standardization for the plain
/// absolute paths photos nearly always have. Standardizing removes "." and ".." components and
/// doubled slashes, expands "~", and drops a leading "/private" (or "/var/automount") after
/// asking the file system, so every path that could need any of that takes the slow road.
nonisolated enum StandardizedPath {
    static func of(_ url: URL) -> String {
        guard url.isFileURL else { return url.standardizedFileURL.path }
        let path = url.path
        if !path.hasPrefix("/") || path.contains("/.") || path.contains("//") || path.contains("~")
            || path.hasPrefix("/private") || path.hasPrefix("/var/automount") {
            return url.standardizedFileURL.path
        }
        return path
    }
}
