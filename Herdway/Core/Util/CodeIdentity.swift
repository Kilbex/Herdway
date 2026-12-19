import Foundation
import Security

// MARK: - Which signature this build carries, and why the folder dialog keeps coming back
//
// macOS does not remember a Desktop/Documents/Downloads grant against the app's path or its bundle id. It
// stores the app's *designated requirement* — the expression that says what counts as this application — and
// checks the running code against it. An ad-hoc signature has no certificate to name, so the requirement is
// the binary's own hash:
//
//     designated => cdhash H"217559…" or cdhash H"21eba4…"
//
// Two hashes, one per architecture slice, and both change with every build. So the answer a person gave the
// last build does not match this one, macOS asks again, and from the outside that reads as "it asks every
// time I open it". A certificate names the signer instead:
//
//     designated => identifier "com.github.Kilbex.herdway" and anchor apple generic
//                   and certificate leaf[subject.CN] = "Apple Development: …"
//
// which is the same expression for every build the certificate signs, so the question is asked once and the
// answer kept. That is the entire difference, and it is a property of the build rather than anything the app
// can do at runtime — so the least Herdway can do is say which of the two it is instead of leaving a person to
// wonder why they are answering the same dialog again.
//
// It files that requirement under the bundle id, though: one answer per app, not one per build. Answering an
// ad-hoc test host or Debug build replaces the requirement the installed copy was answered under, so a copy that
// has not changed at all is asked again the next time it opens. The privacy log of the Mac this was written on shows 24 answers in four hours,
// eight rounds of three, each for a different ad-hoc build. The certificate therefore has to be behind every
// build, not only the installed one, which is what `tools/signing.sh pin` arranges.

/// The code signature of the running copy of Herdway.
enum CodeIdentity {
    struct Signature: Sendable, Hashable {
        /// No signature at all.
        var isUnsigned = false
        /// Signed, but with no certificate — the requirement is pinned to the binary's hash.
        var isAdHoc = false
        /// The leaf certificate's common name, e.g. "Apple Development: Example Developer (ABCDE12345)".
        var authority: String? = nil
        var teamIdentifier: String? = nil

        /// True when this build's code identity is the same as the next build's, so a folder grant survives.
        var survivesRebuild: Bool { !isUnsigned && !isAdHoc }

        /// How to describe the signature itself, for Diagnostics.
        var label: String {
            if isUnsigned { return HerdwayL10n.string("unsigned") }
            if isAdHoc { return HerdwayL10n.string("ad-hoc (no certificate)") }
            return authority ?? teamIdentifier ?? HerdwayL10n.string("signed")
        }

        /// What this signature means for the folder dialogs, said in the app rather than left to be guessed.
        var folderConsentNote: String {
            guard !survivesRebuild else {
                let signer = authority ?? teamIdentifier ?? HerdwayL10n.string("a certificate")
                return HerdwayL10n.format("This build is signed by %@. Its code identity is the same in every build signed the same way, so macOS keeps your answer and asks only once. It keeps one answer per app, though: opening a copy of Herdway signed some other way replaces it.", signer)
            }
            if isUnsigned {
                return HerdwayL10n.string("This build carries no signature, so its code identity is the binary's own hash. macOS keeps one answer per app and checks it against that hash, so once another build of Herdway has been answered — a newer version, or one built from source — it asks for these folders again. A build signed with a certificate keeps one identity from build to build; to build Herdway that way, run `tools/signing.sh pin` once.")
            }
            return HerdwayL10n.string("This build is ad-hoc signed, so its code identity is the binary's own hash. macOS keeps one answer per app and checks it against that hash, so once another build of Herdway has been answered — a newer version, or one built from source — it asks for these folders again. A build signed with a certificate keeps one identity from build to build; to build Herdway that way, run `tools/signing.sh pin` once.")
        }
    }

    /// Read once. The signature of a running process cannot change under it.
    static let current: Signature = read()

    /// What identifies this build, for anything cached that must not outlive the code that wrote it.
    ///
    /// `kSecCodeInfoUnique` is the code directory hash: a digest over the binary's own pages, so it differs
    /// between any two builds whose bytes differ — a reader edit, a price row, a compiler flag. Nothing has to
    /// be remembered for it to change, which is the entire reason it is used instead of a version constant.
    /// The comment at the top of this file is about the same hash from the other side: what makes it a poor
    /// identity for a folder grant is exactly what makes it a good one for a cache.
    ///
    /// The fallback — the executable's own size and modification date — is reached only by a copy with no
    /// signature at all, and is build-unique for the same reason `SessionIndexer.fingerprint` is file-unique.
    static let buildFingerprint: String = readBuildFingerprint()

    private static func readBuildFingerprint() -> String {
        var code: SecCode?
        var stat: SecStaticCode?
        var raw: CFDictionary?
        if SecCodeCopySelf(SecCSFlags(rawValue: 0), &code) == errSecSuccess, let code,
           SecCodeCopyStaticCode(code, SecCSFlags(rawValue: 0), &stat) == errSecSuccess, let stat,
           SecCodeCopySigningInformation(stat, SecCSFlags(rawValue: 0), &raw) == errSecSuccess,
           let info = raw as? [String: Any],
           let unique = info[kSecCodeInfoUnique as String] as? Data, !unique.isEmpty {
            return "cd:" + unique.map { String(format: "%02x", $0) }.joined()
        }
        guard let exe = Bundle.main.executableURL else { return "exe:unknown" }
        return "exe:\(FS.fileSize(exe)):\(FS.modificationDate(exe)?.timeIntervalSince1970 ?? 0)"
    }

    private static func read() -> Signature {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(rawValue: 0), &code) == errSecSuccess, let code else {
            return Signature(isUnsigned: true)
        }
        var stat: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(rawValue: 0), &stat) == errSecSuccess, let stat else {
            return Signature(isUnsigned: true)
        }
        var raw: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation)
        guard SecCodeCopySigningInformation(stat, flags, &raw) == errSecSuccess,
              let info = raw as? [String: Any] else {
            return Signature(isUnsigned: true)
        }
        // No identifier means nothing signed it. `SecCodeCopySigningInformation` succeeds for unsigned code
        // and simply returns a dictionary with nothing in it, so the absence is the test.
        guard info[kSecCodeInfoIdentifier as String] != nil else { return Signature(isUnsigned: true) }

        // `kSecCodeSignatureAdhoc`. Named here rather than imported because the Swift overlay does not export
        // the flag constants.
        let adhocBit: UInt32 = 0x2
        let signatureFlags = (info[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        var out = Signature(isAdHoc: signatureFlags & adhocBit != 0)
        out.teamIdentifier = info[kSecCodeInfoTeamIdentifier as String] as? String
        if let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certs.first {
            out.authority = SecCertificateCopySubjectSummary(leaf) as String?
        }
        return out
    }
}
