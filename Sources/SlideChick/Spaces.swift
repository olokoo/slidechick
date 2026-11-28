import Foundation

/// Which Mission Control Space is showing. macOS has no public way to ask, so this
/// uses a private window-server call, looked up at runtime. If it ever goes
/// missing, `current` is nil and Ribbon behaves as if there were only one Space.
enum Spaces {
    private typealias ConnectionFn = @convention(c) () -> Int32
    private typealias ActiveSpaceFn = @convention(c) (Int32) -> UInt64

    private static let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static func symbol<T>(_ names: [String], as type: T.Type) -> T? {
        for name in names {
            if let p = dlsym(handle, name) { return unsafeBitCast(p, to: type) }
        }
        return nil
    }
    private static let connection = symbol(["SLSMainConnectionID", "CGSMainConnectionID"], as: ConnectionFn.self)
    private static let activeSpace = symbol(["SLSGetActiveSpace", "CGSGetActiveSpace"], as: ActiveSpaceFn.self)

    static var current: UInt64? {
        guard let connection, let activeSpace else { return nil }
        let id = activeSpace(connection())
        return id == 0 ? nil : id
    }
}
