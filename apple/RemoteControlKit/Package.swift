// swift-tools-version:6.0
import PackageDescription

// What touching an iPhone means for a remote computer, without a screen, a
// session or UIKit: gestures to pointer reports, the zoomed picture's
// geometry, typed text to key presses, the on-screen keyboard's keys.
let package = Package(
    name: "RemoteControlKit",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [.library(name: "RemoteControlKit", targets: ["RemoteControlKit"])],
    targets: [
        .target(name: "RemoteControlKit", resources: [.process("Resources")]),
        .testTarget(name: "RemoteControlKitTests", dependencies: ["RemoteControlKit"]),
    ]
)
