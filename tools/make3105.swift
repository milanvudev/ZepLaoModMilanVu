// Sinh file patch .3105 cho app 3105 (YangJiiii/3105).
// Port trực tiếp từ ThreeOneOSFive/helpers/PatchPackageCodec.swift:
//   file = magic "3105PATCH\0" + binary plist Envelope
//   Envelope.encryptedPayload = AES.GCM.seal(payloadPlist, key=contentKey,
//                          aad="3105PATCH/v<schema>/payload/<packageUUID>")
//   Payload = binary plist { project: PatchProject, replacementDigests: {ruleID: sha256(data)} }
// Chạy: swift tools/make3105.swift <dylib> <filter.plist> <out.3105>
import Foundation
import CryptoKit

// MARK: - Models (giống hệt Codable synthesis của app)

struct PatchDirectory: Codable {
    var id: UUID
    var bundleID: String
    var relativePath: String
}

struct PatchRule: Codable {
    var id: UUID
    var bundleID: String
    var relativePath: String
    var replacementFilename: String
    var replacementData: Data
}

struct PatchProject: Codable {
    var id: UUID
    var name: String
    var author: String
    var isPrivate: Bool
    var createdAt: Date
    var updatedAt: Date
    var bundleIdentifiers: [String]
    var directories: [PatchDirectory]
    var rules: [PatchRule]
}

private struct Payload: Codable {
    let project: PatchProject
    let replacementDigests: [String: Data]
}

private struct Envelope: Codable {
    let schemaVersion: Int
    let keyAADVersion: Int?
    let packageID: UUID
    let isPasswordProtected: Bool
    let kdfSalt: Data?
    let kdfIterations: Int?
    let wrappedContentKey: Data?
    let publicContentKey: Data?
    let keyFingerprint: Data
    let encryptedPayload: Data
}

// MARK: - Codec

let magic = Data("3105PATCH\0".utf8)
let schemaVersion = 3 // PatchPackageCodec.latestSchemaVersion
let bundleID = "vn.com.vng.zingalo"
let patchName = "ZepLaoModMilanVu"
let patchAuthor = "milanvu"

func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

func makeRule(fileURL: URL, relativePath: String) throws -> PatchRule {
    let data = try Data(contentsOf: fileURL)
    return PatchRule(
        id: UUID(),
        bundleID: bundleID,
        relativePath: relativePath,
        replacementFilename: fileURL.lastPathComponent,
        replacementData: data
    )
}

let args = CommandLine.arguments
guard args.count == 4 else {
    FileHandle.standardError.write("usage: make3105 <dylib> <filter.plist> <out.3105>\n".data(using: .utf8)!)
    exit(2)
}
let dylibURL = URL(fileURLWithPath: args[1])
let plistURL = URL(fileURLWithPath: args[2])
let outURL = URL(fileURLWithPath: args[3])

// File đáp vào container data của Zalo tại các path này (sửa ở đây nếu cần)
let rules = try [
    makeRule(fileURL: dylibURL, relativePath: "ZepLaoMod/ZaloXposediOS.dylib"),
    makeRule(fileURL: plistURL, relativePath: "ZepLaoMod/ZaloXposediOS.plist"),
]

let now = Date()
let project = PatchProject(
    id: UUID(),
    name: patchName,
    author: patchAuthor,
    isPrivate: false,
    createdAt: now,
    updatedAt: now,
    bundleIdentifiers: [bundleID],
    directories: [],
    rules: rules
)

// contentKey random 32 bytes (bản không password -> publicContentKey = key)
var rng = SystemRandomNumberGenerator()
let contentKey = Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &rng) })

let payload = Payload(
    project: project,
    replacementDigests: Dictionary(uniqueKeysWithValues: rules.map {
        ($0.id.uuidString, sha256($0.replacementData))
    })
)

let plistEncoder = PropertyListEncoder()
plistEncoder.outputFormat = .binary
let payloadData = try plistEncoder.encode(payload)

let payloadAAD = Data("3105PATCH/v\(schemaVersion)/payload/\(project.id.uuidString)".utf8)
let sealedBox = try AES.GCM.seal(
    payloadData,
    using: SymmetricKey(data: contentKey),
    authenticating: payloadAAD
)
guard let combined = sealedBox.combined else {
    FileHandle.standardError.write("AES.GCM seal failed\n".data(using: .utf8)!)
    exit(1)
}

let envelope = Envelope(
    schemaVersion: schemaVersion,
    keyAADVersion: nil,
    packageID: project.id,
    isPasswordProtected: false,
    kdfSalt: nil,
    kdfIterations: nil,
    wrappedContentKey: nil,
    publicContentKey: contentKey,
    keyFingerprint: sha256(contentKey),
    encryptedPayload: combined
)

let envelopeData = try plistEncoder.encode(envelope)
var fileData = magic
fileData.append(envelopeData)
try fileData.write(to: outURL)
FileHandle.standardOutput.write("wrote \(outURL.path) (\(fileData.count) bytes, schema v\(schemaVersion))\n".data(using: .utf8)!)
