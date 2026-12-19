import Foundation

enum AssetDetectionConfidence: String {
    case signatureVerified = "Signature verified"
    case extensionOnly = "Extension recognized; structure not verified"
    case signatureMismatch = "Extension/signature mismatch"
    case unknown = "Unknown format"
}

struct AssetDetectionResult {
    let displayName: String
    let confidence: AssetDetectionConfidence
    let signature: String
    let explanation: String
    let extensionName: String
}

enum AssetFormatRegistry {
    private struct SignatureRule {
        let name: String
        let bytes: [UInt8]
        let extensions: Set<String>
        let explanation: String
    }

    private static let rules: [SignatureRule] = [
        .init(name: "RSC7 resource container", bytes: Array("RSC7".utf8), extensions: ["ytd", "ydr", "ydd", "yft", "ybn", "ycd", "ymap", "ytyp", "ynv", "ypt"], explanation: "RAGE resource envelope detected. The specific resource payload still requires a format-specific parser."),
        .init(name: "GTA IV / RAGE RSC5 resource", bytes: [0x52, 0x53, 0x43, 0x05], extensions: ["wtd", "wdr", "wdd", "wft", "wbd", "wbn", "wpl", "wnv", "wad"], explanation: "RSC5 header (GTA IV-era RAGE resource). Recognised by signature only: this app has no parser for its contents, so it is inspected and preserved, never rebuilt."),
        .init(name: "GTA IV / RAGE RSC5 resource (big-endian)", bytes: [0x05, 0x43, 0x53, 0x52], extensions: ["wtd", "wdr", "wdd", "wft", "wbd", "wbn", "wpl"], explanation: "Byte-swapped RSC5 header (console build). Recognised by signature only; preserved."),
        .init(name: "RPF6 archive", bytes: Array("RPF6".utf8), extensions: ["rpf"], explanation: "RPF6 (RDR-era) header. Not readable here: only RPF7 directories are parsed."),
        .init(name: "RPF3/RPF2 archive (GTA IV)", bytes: Array("RPF3".utf8), extensions: ["rpf", "img"], explanation: "GTA IV archive header. Not readable here: only RPF7 directories are parsed."),
        .init(name: "RPF2 archive (GTA IV)", bytes: Array("RPF2".utf8), extensions: ["rpf", "img"], explanation: "GTA IV archive header. Not readable here: only RPF7 directories are parsed."),
        .init(name: "GXT2 text table", bytes: Array("2TXG".utf8), extensions: ["gxt2"], explanation: "GTA V GXT2 string table (hash → text). Recognised by signature; entries are not edited here."),
        .init(name: "AWC audio container", bytes: Array("ADAT".utf8), extensions: ["awc"], explanation: "GTA V audio wave container (little-endian). Streams and chunks are listed by the audio engine; audio is never re-encoded."),
        .init(name: "AWC audio container (big-endian)", bytes: Array("TADA".utf8), extensions: ["awc"], explanation: "GTA V audio wave container (big-endian). Listed, never re-encoded."),
        .init(name: "GTA V RPF7 archive", bytes: Array("7FPR".utf8), extensions: ["rpf"], explanation: "GTA V archive header in the game's own byte order (0x52504637). Unencrypted NONE/OPEN archives are browsed and optimised; AES/NG encryption is not bypassed."),
        .init(name: "RPF7 archive", bytes: Array("RPF7".utf8), extensions: ["rpf"], explanation: "RPF7 header detected. Dedicated reader supports unencrypted NONE/OPEN directory browsing and selected entry extraction; new OPEN archive writing is available from Mod Projects. AES/NG encryption is unsupported."),
        .init(name: "DDS texture", bytes: Array("DDS ".utf8), extensions: ["dds"], explanation: "DDS header detected. Preview decoder supports BC1/BC2/BC3/BC4/BC5 UNORM and 32-bit masked RGB(A); other variants remain unsupported."),
        .init(name: "PNG image", bytes: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], extensions: ["png"], explanation: "PNG image signature detected."),
        .init(name: "JPEG image", bytes: [0xFF, 0xD8, 0xFF], extensions: ["jpg", "jpeg"], explanation: "JPEG image signature detected."),
        .init(name: "BMP image", bytes: [0x42, 0x4D], extensions: ["bmp"], explanation: "Bitmap signature detected."),
        .init(name: "TIFF image (little-endian)", bytes: [0x49, 0x49, 0x2A, 0x00], extensions: ["tif", "tiff"], explanation: "Little-endian TIFF signature detected."),
        .init(name: "TIFF image (big-endian)", bytes: [0x4D, 0x4D, 0x00, 0x2A], extensions: ["tif", "tiff"], explanation: "Big-endian TIFF signature detected."),
        .init(name: "ZIP container", bytes: [0x50, 0x4B, 0x03, 0x04], extensions: ["zip", "oiv"], explanation: "ZIP local-file header detected. OIV installation semantics are not validated by signature alone."),
        .init(name: "7-Zip archive", bytes: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C], extensions: ["7z"], explanation: "7-Zip signature detected."),
        .init(name: "RAR archive", bytes: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07], extensions: ["rar"], explanation: "RAR signature detected. Reader support depends on archive variant and codec."),
        .init(name: "GZIP stream", bytes: [0x1F, 0x8B], extensions: ["gz", "tgz"], explanation: "GZIP stream signature detected."),
        .init(name: "PDF document", bytes: Array("%PDF-".utf8), extensions: ["pdf"], explanation: "PDF header detected; PDF rendering is not provided by this asset inspector."),
        .init(name: "WAVE audio", bytes: Array("RIFF".utf8), extensions: ["wav"], explanation: "RIFF container detected. The WAVE form marker must be checked separately before treating it as audio.")
    ]

    private static let knownExtensions: [String: String] = [
        "ydr": "GTA V drawable resource", "ydd": "GTA V drawable dictionary",
        "yft": "GTA V fragment resource", "ybn": "GTA V collision resource",
        "ycd": "GTA V animation dictionary", "ymap": "GTA V map resource",
        "ytyp": "GTA V archetype resource", "ynv": "GTA V navigation resource",
        "ypt": "GTA V particle resource", "ymt": "GTA V metadata resource",
        "fxc": "GTA V shader cache/resource", "awc": "GTA V audio container",
        "asi": "ASI Script Hook plugin binary", "dll": "Dynamic-link library / Script Hook plugin",
        "lua": "Lua script source", "cs": "C# script source", "js": "JavaScript source",
        "rpf": "GTA V archive", "ynd": "GTA V path-node resource", "yld": "GTA V cloth resource", "gxt2": "GTA V text table", "gxt": "GTA text table (older GXT)",
        "wtd": "GTA IV texture dictionary", "wdr": "GTA IV drawable", "wdd": "GTA IV drawable dictionary", "wft": "GTA IV fragment",
        "wpl": "GTA IV placement", "wbd": "GTA IV collision dictionary", "wbn": "GTA IV collision", "wnv": "GTA IV navigation",
        "7z": "7-Zip archive", "rar": "RAR archive", "ymf": "GTA V manifest", "yvr": "GTA V vehicle record", "ywr": "GTA V waypoint record", "oiv": "OpenIV installation package", "zip": "ZIP mod package",
        "rel": "GTA V audio/configuration resource", "meta": "Game metadata text",
        "xml": "XML document", "ini": "INI configuration", "dat": "Data file", "json": "JSON document", "txt": "Text document", "cfg": "Configuration text",
        "tga": "Targa image", "exr": "OpenEXR image", "hdr": "HDR image",
        "obj": "Wavefront OBJ interchange model", "mtl": "Wavefront material library",
        "dae": "COLLADA interchange model", "scn": "SceneKit scene", "usdz": "USDZ 3D scene",
        "stl": "STereoLithography mesh", "ply": "Polygon File Format mesh"
    ]

    static func inspect(url: URL) throws -> AssetDetectionResult {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else {
            throw NSError(domain: "YTDStudio.AssetDetection", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Only regular files can be inspected."])
        }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 512) ?? Data()
        let bytes = Array(header)
        let ext = url.pathExtension.lowercased()
        let hex = bytes.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")

        if let rule = rules.first(where: { bytes.starts(with: $0.bytes) }) {
            let matchesExtension = ext.isEmpty || rule.extensions.contains(ext)
            return AssetDetectionResult(
                displayName: rule.name,
                confidence: matchesExtension ? .signatureVerified : .signatureMismatch,
                signature: hex,
                explanation: matchesExtension ? rule.explanation : "\(rule.explanation) The detected signature does not match the .\(ext) extension.",
                extensionName: ext
            )
        }

        if let name = knownExtensions[ext] {
            return AssetDetectionResult(
                displayName: name,
                confidence: .extensionOnly,
                signature: hex,
                explanation: "The extension is recognized, but no reliable signature rule is available. The file's internal structure has not been validated and may not be editable.",
                extensionName: ext
            )
        }

        return AssetDetectionResult(
            displayName: "Unrecognized binary or document",
            confidence: .unknown,
            signature: hex,
            explanation: "No known signature or registered extension matched. The file is preserved as-is; no format-specific interpretation is attempted.",
            extensionName: ext
        )
    }
}
