// The GPU of a connected iPad, so an install builds the iPad version's pipeline archive for that iPad alone (owner decision 2026-11-29): each GPU's archive adds about
// 650 MB to the app (Breath of the Wild), and an iPad opens only the one named after its own GPU (nvn_mtl.m pso_bundle_file, <architecture>.mtl4a).
// From the device's model identifier (devicectl's hardwareProperties.productType, iPad16,3), never its marketing name. The table is Xcode's device list
// (Platforms/iPhoneOS.platform/usr/standalone/device_traits.db, Devices.ProductType joined with DeviceTraits.GPUArchName, Xcode 27.2 and 27.3 alike): the iPads
// the iPad build is for. An identifier not in it (a newer iPad, or one below the M3) gets no --gpu: the build's full list (dm/ios/tools/devices.py), never a guess.
// The "For iPad" build in the build menu has no device, so it keeps the full list too. The iPad mini 8 (A20 Pro) is not an iPad build device: it takes the A20 build,
// the iPhone one (owner, 2026-12-01; a20iPads, BuildRequest.Target.forDevice).
import Foundation

enum IPadGPU {
    /// The iPad build's GPUs when no single iPad is named (dm/ios/tools/devices.py, ipad's gpus): M3, M4 and M5
    static let fullList = ["g15g", "g16g", "g17g"]

    /// The iPads with the A20 Pro (the iPad mini 8): they take the A20 build, the iPhone one, never the iPad build (BuildRequest.Target.forDevice)
    static let a20iPads: Set<String> = ["iPad19,1", "iPad19,2"]
    /// Whether an iPad with this model identifier has the A20 Pro (thinning variants read as their identifier); false for an identifier the set does not have
    static func isA20(productType: String?) -> Bool { identifier(productType).map(a20iPads.contains) ?? false }

    /// Model identifier → the GPU architecture as the build's --gpu takes it (without the applegpu_ prefix)
    static let byProductType: [String: String] = {
        var t: [String: String] = [:]
        for (gpu, types) in [
            ("g15g", ["iPad15,3", "iPad15,4", "iPad15,5", "iPad15,6"]),                                    // M3: iPad Air 11-inch and 13-inch (M3)
            ("g16g", ["iPad16,3", "iPad16,4", "iPad16,5", "iPad16,6",                                      // M4: iPad Pro 11-inch and 13-inch (M4)
                      "iPad16,8", "iPad16,9", "iPad16,10", "iPad16,11"]),                                   //     iPad Air 11-inch and 13-inch (M4)
            ("g17g", ["iPad17,1", "iPad17,2", "iPad17,3", "iPad17,4"]),                                    // M5: iPad Pro 11-inch and 13-inch (M5)
        ] { for p in types { t[p] = gpu } }
        return t
    }()

    /// The GPU of an iPad with this model identifier, or nil when the table does not have it. Xcode's thinning variants (iPad16,3-A) read as their identifier
    static func gpu(productType: String?) -> String? { identifier(productType).flatMap { byProductType[$0] } }
    /// The model identifier without Xcode's thinning suffix (iPad16,3-A reads as iPad16,3); nil when empty
    static func identifier(_ productType: String?) -> String? {
        guard var p = productType?.trimmingCharacters(in: .whitespaces), !p.isEmpty else { return nil }
        if let dash = p.lastIndex(of: "-"), p[p.index(after: dash)...].count == 1 { p = String(p[..<dash]) }
        return p
    }
    /// The GPU an install on this device narrows the iPad build to: nil for an iPhone, or an iPad the table does not know (the full list)
    static func gpu(for d: DeviceInfo) -> String? { d.isIPad ? gpu(productType: d.productType) : nil }

    /// The IPA an install for one iPad GPU writes (certificate signing; the Xcode route makes no IPA): in the build folder, never over <name>-iPad.ipa, the full list's,
    /// which the game's page offers to other sideloading tools
    static func installIPA(work: URL, gpu: String) -> URL { work.appending(path: "ipad-\(gpu).ipa") }
    /// The other GPUs' install IPAs in the build folder (and their pack index, pack_ipa.py's <IPA>.idx): removed by exact name before a build for this one, so the folder
    /// holds one at a time
    static func otherInstallIPAs(work: URL, gpu: String) -> [URL] {
        Set(byProductType.values).subtracting([gpu]).sorted().flatMap { g -> [URL] in
            let ipa = installIPA(work: work, gpu: g)
            return [ipa, ipa.deletingLastPathComponent().appending(path: ipa.lastPathComponent + ".idx")]
        }
    }
}
