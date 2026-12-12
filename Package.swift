// swift-tools-version:5.10
import PackageDescription

// The CLI embeds Resources/Info.plist into the binary so macOS can show the
// Calendar permission prompt (EventKit refuses access to tools without one).
let infoPlist = Context.packageDirectory + "/Resources/Info.plist"

let package = Package(
    name: "acal",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "acal",
            path: "Sources/acal",
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist", "-Xlinker", infoPlist,
                ]),
            ]
        ),
        .testTarget(name: "acalTests", dependencies: ["acal"], path: "Tests/acalTests"),
    ]
)
