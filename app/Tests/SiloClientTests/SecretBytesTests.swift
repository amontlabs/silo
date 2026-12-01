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

    @Test func writingAnUnfilledSecretFillsIt() {
        let secret = SecretBytes(count: 4)
        #expect(secret.isWiped)
        secret.withMutableBytes { $0.copyBytes(from: [1, 2, 3, 4]) }
        #expect(!secret.isWiped)
        #expect(secret.withUnsafeBytes { Array($0) } == [1, 2, 3, 4])
    }

    /// The bytes count as a secret only once the write has returned.
    @Test func aSecretIsNotFilledWhileItIsBeingWritten() {
        let secret = SecretBytes(count: 4)
        let seenInside = secret.withMutableBytes { bytes -> Bool in
            bytes.copyBytes(from: [1, 2, 3, 4])
            return secret.isWiped
        }
        #expect(seenInside)
        #expect(!secret.isWiped)
    }

    /// A write that throws leaves no partial secret: the bytes are wiped and are never handed on.
    @Test func aWriteThatThrowsLeavesTheSecretWipedForGood() {
        struct Broke: Error {}
        let secret = SecretBytes(count: 4)
        #expect(throws: Broke.self) {
            try secret.withMutableBytes { (bytes) throws(Broke) -> Void in
                bytes.copyBytes(from: [1, 2])
                throw Broke()
            }
        }
        #expect(secret.isWiped)
        #expect(Self.allZero(secret))
        #expect(throws: SiloError.failed(.invalidArgument, message: "secret was already wiped")) {
            try secret.consumeAndWipe { (_) throws(SiloError) -> Void in }
        }
        let offered = secret.withMutableBytes { $0.count }
        #expect(offered == 0)
        #expect(secret.isWiped)
    }

    /// A secret wiped or handed on from inside its own write stays spent when the write returns:
    /// the zeros, or bytes written after the wipe, are never taken for a secret.
    @Test func aSecretSpentDuringItsWriteStaysSpent() {
        for spend in [{ (s: SecretBytes) in s.wipe() }, { s in _ = try? s.consumeAndWipe { (_) throws(SiloError) -> Void in } }] {
            let secret = SecretBytes(count: 4)
            secret.withMutableBytes { bytes in
                bytes.copyBytes(from: [1, 2, 3, 4])
                spend(secret)
                bytes.copyBytes(from: [5, 6, 7, 8])
            }
            #expect(secret.isWiped)
            #expect(Self.allZero(secret))
            var ran = false
            #expect(throws: SiloError.failed(.invalidArgument, message: "secret was already wiped")) {
                try secret.consumeAndWipe { (_) throws(SiloError) -> Void in ran = true }
            }
            #expect(!ran)
        }
    }

    /// Once handed on or wiped, a secret is spent: a later write gets no bytes and leaves it
    /// wiped.
    @Test func aSpentSecretCannotBeFilledAgain() throws {
        for spend in [{ (s: SecretBytes) in s.wipe() }, { s in _ = try? s.consumeAndWipe { (_) throws(SiloError) -> Void in } }] {
            let secret = SecretBytes(copying: Array("ghp_once".utf8))
            spend(secret)
            let offered = secret.withMutableBytes { bytes -> Int in
                if bytes.count == 8 { bytes.copyBytes(from: Array("ghp_next".utf8)) }
                return bytes.count
            }
            #expect(offered == 0)
            #expect(secret.isWiped)
            #expect(Self.allZero(secret))
            var ran = false
            #expect(throws: SiloError.failed(.invalidArgument, message: "secret was already wiped")) {
                try secret.consumeAndWipe { (_) throws(SiloError) -> Void in ran = true }
            }
            #expect(!ran)
        }
    }

    /// No bytes are no secret, whether copied or written.
    @Test func noBytesAreNeverASecret() {
        let copied = SecretBytes(copying: [UInt8]())
        let written = SecretBytes(count: 0)
        written.withMutableBytes { _ in }
        for secret in [copied, written] {
            #expect(secret.isWiped)
            var ran = false
            #expect(throws: SiloError.failed(.invalidArgument, message: "secret was never filled")) {
                try secret.consumeAndWipe { (_) throws(SiloError) -> Void in ran = true }
            }
            #expect(!ran)
        }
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
