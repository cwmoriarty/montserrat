import Foundation
import MontserratFSKit

#if canImport(FSKit) && canImport(ExtensionFoundation)
import FSKit
import ExtensionFoundation

@available(macOS 15.4, *)
struct MontserratUnaryFSExtension: UnaryFileSystemExtension {
    let fileSystem = Ext4FSUnaryFileSystem()

    init() {}
}

if #available(macOS 15.4, *) {
    do {
        try MainActor.assumeIsolated {
            try MontserratUnaryFSExtension.main()
        }
    } catch {
        fputs("MontserratFSKitExtension failed to start: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
} else {
    fputs("FSKit requires macOS 15.4 or later.\n", stderr)
    exit(1)
}
#else
fputs("FSKit is not available on this platform.\n", stderr)
exit(1)
#endif
