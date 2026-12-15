# Development

Squirrel is an Xcode project built with Swift 6 and SwiftUI. The project is generated from [project.yml](../project.yml) with XcodeGen, and Sparkle comes in through Swift Package Manager.

From the repository root:

```sh
open Squirrel.xcodeproj
xcodebuild test -project Squirrel.xcodeproj -scheme Squirrel -destination 'platform=macOS'
```

The [macOS test workflow](../.github/workflows/macos.yml) runs the suite for pull requests and pushes to main. It uses the committed Xcode project and Swift package lockfile. Run `xcodegen generate` after adding source files or changing `project.yml`.

The reliability tests use loopback NUT servers, an in-memory history store and a recording power-source publisher. They check the snapshots sent by the monitor without publishing a UPS or triggering a shutdown. A hardware outage and recovery test is still needed to confirm how macOS handles a particular UPS.

The NUT client applies one deadline to each request, including all rows of a list. Replies are limited to 64 KiB per line, 1 MiB total and 4,096 lines. Discovery shares these limits across each probe. A failed request discards its socket so polling can reconnect.

See the [documentation index](README.md) and [design notes](../DESIGN.md) for more context.
