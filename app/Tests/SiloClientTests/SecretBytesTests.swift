import Foundation
import Testing

@testable import SiloClient

@Suite struct SecretBytesTests {
    static func allZero(_ secret: SecretBytes) -> Bool {
        secret.withUnsafeBytes { $0.allSatisfy { $0 == 0 } }
    }

    @Test func wipeZeroesEveryByteInPlace() {
        let secret = SecretBytes(copying: Array("ghp_0123456789abcdef".utf8))
        let address = secret.withUnsafeBytes { $0.baseAddress }
        #expect(!Self.allZero(secret))
        #expect(!secret.isWiped)
        secret.wipe()
        #expect(secret.isWiped)
        #expect(secret.count == 20)
        #expect(Self.allZero(secret))
        // The same memory, not a fresh copy.
        #expect(secret.withUnsafeBytes { $0.baseAddress } == address)
    }

    @Test func writingAgainClearsTheWipedMark() {
        let secret = SecretBytes(count: 4)
        secret.wipe()
        secret.withMutableBytes { $0.copyBytes(from: [1, 2, 3, 4]) }
        #expect(!secret.isWiped)
        #expect(secret.withUnsafeBytes { Array($0) } == [1, 2, 3, 4])
    }

    @Test func aSecretNeverPrintsItsBytes() {
        let secret = SecretBytes(copying: Array("hunter2".utf8))
        for text in [secret.description, secret.debugDescription, "\(secret)", String(reflecting: secret)] {
            #expect(!text.contains("hunter2"))
            #expect(!text.contains("104"), "a byte of it printed as a number")
        }
        #expect(Mirror(reflecting: secret).children.isEmpty)
    }

    @Test func anEmptySecretIsFine() {
        let secret = SecretBytes(count: 0)
        secret.wipe()
        #expect(secret.count == 0)
        #expect(secret.isWiped)
    }
}

@Suite struct SecretBytesLockTests {
    @Test func readingTheWipedMarkInsideAReadDoesNotDeadlock() {
        let secret = SecretBytes(copying: [1, 2, 3])
        let wiped = secret.withUnsafeBytes { _ in secret.isWiped }
        #expect(!wiped)
        secret.withMutableBytes { _ in _ = secret.count }
    }

    @Test func consumeAndWipeWipesEvenWhenTheCallFails() {
        let secret = SecretBytes(copying: Array("abc".utf8))
        #expect(throws: SiloError.failed(.portBusy, message: "x")) {
            try secret.consumeAndWipe { (_) throws(SiloError) -> Void in throw .failed(.portBusy, message: "x") }
        }
        #expect(secret.isWiped && SecretBytesTests.allZero(secret))
        let seen = try? secret.consumeAndWipe { (_) throws(SiloError) -> Int in 1 }
        #expect(seen == nil)
    }
}
