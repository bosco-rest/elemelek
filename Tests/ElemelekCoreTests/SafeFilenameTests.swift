import Foundation
import Testing
@testable import ElemelekCore

@Suite struct SafeFilenameTests {
    @Test func stripsPathTraversalAndSeparators() {
        #expect(SafeFilename.sanitize("../../../../Users/paul/.zshrc") == "zshrc")
        #expect(SafeFilename.sanitize("a/../../../../tmp/pwned.sh") == "pwned.sh")
        #expect(SafeFilename.sanitize("..\\..\\Windows\\system32\\cmd.exe") == "cmd.exe")
        #expect(SafeFilename.sanitize("..") == "file")
        #expect(SafeFilename.sanitize(".") == "file")
        #expect(SafeFilename.sanitize("   ") == "file")
    }

    @Test func preservesNormalFilenames() {
        #expect(SafeFilename.sanitize("report 2026.pdf") == "report 2026.pdf")
        #expect(SafeFilename.sanitize("zażółć.png") == "zażółć.png")
    }

    @Test func containedURLStaysInsideDirectory() {
        let dir = URL(fileURLWithPath: "/tmp/ElemelekMedia", isDirectory: true)
        let url = SafeFilename.containedURL(in: dir, prefix: "ev/1", name: "a/../../../../etc/passwd")
        #expect(url != nil)
        #expect(url!.path.hasPrefix("/tmp/ElemelekMedia/"))
        #expect(url!.lastPathComponent == "1-passwd")
    }
}
