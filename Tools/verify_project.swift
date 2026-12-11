// 在没有 Xcode 的机器上检查归档结构。不能替代 Xcode 构建。
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

enum Invalid: Error { case project(String) }
func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw Invalid.project(message) }
}
let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
let project = root.appendingPathComponent("EEGStudio.xcodeproj", isDirectory: true)
let contents = try Data(contentsOf: project.appendingPathComponent("project.pbxproj"))
let plist = try PropertyListSerialization.propertyList(from: contents, options: [], format: nil)
guard let graph = plist as? [String: Any], let objects = graph["objects"] as? [String: [String: Any]],
      let rootID = graph["rootObject"] as? String, let entry = objects[rootID],
      let targets = entry["targets"] as? [String], let group = entry["mainGroup"] as? String else {
    throw Invalid.project("无法读取工程结构")
}
try require(targets.count == 2, "应有应用和测试目标")
let names = targets.compactMap { objects[$0]?["name"] as? String }
try require(names == ["EEGStudio", "EEGStudioTests"], "目标不匹配")
var fileRefs = [String: URL]()
func verifyGroup(_ id: String, folder: URL) throws {
    guard let object = objects[id], let children = object["children"] as? [String] else {
        throw Invalid.project("无法读取分组")
    }
    let base = object["path"].map { folder.appendingPathComponent(String(describing: $0), isDirectory: true) } ?? folder
    for child in children {
        guard let item = objects[child] else { throw Invalid.project("引用对象缺失") }
        if item["isa"] as? String == "PBXGroup" {
            try verifyGroup(child, folder: base)
        } else if item["sourceTree"] as? String == "<group>", let path = item["path"] as? String {
            let url = base.appendingPathComponent(path)
            try require(FileManager.default.fileExists(atPath: url.path), "文件缺失 \(url.path)")
            fileRefs[child] = url
        }
    }
}
try verifyGroup(group, folder: root)
func phaseFiles(target: String, isa: String) throws -> Set<String> {
    guard let phases = objects[target]?["buildPhases"] as? [String],
          let phase = phases.compactMap({ objects[$0] }).first(where: { $0["isa"] as? String == isa }),
          let items = phase["files"] as? [String] else { throw Invalid.project("缺少 \(isa)") }
    return Set(try items.map { id in
        guard let file = objects[id]?["fileRef"] as? String, let url = fileRefs[file] else {
            throw Invalid.project("构建引用无对应文件")
        }
        return url.lastPathComponent
    })
}
let sources = try phaseFiles(target: targets[0], isa: "PBXSourcesBuildPhase")
let testFiles = try phaseFiles(target: targets[1], isa: "PBXSourcesBuildPhase")
let resources = try phaseFiles(target: targets[0], isa: "PBXResourcesBuildPhase")
try require(sources == ["AppDelegate.swift", "StudioViewController.swift", "Plots.swift", "EDF.swift",
                        "DataSource.swift", "RingBuffer.swift", "SignalProcessing.swift", "StreamProcessor.swift"], "App 源文件不匹配")
try require(testFiles == ["CoreTests.swift"], "测试目标不匹配")
try require(resources == ["S001R04.edf", "DATA_NOTICE.txt"], "资源未打入 App")
let configs = objects.values.compactMap { $0["buildSettings"] as? [String: String] }
try require(configs.filter { $0["SWIFT_VERSION"] == "6.0" && $0["IPHONEOS_DEPLOYMENT_TARGET"] == "15.0" }.count == 2,
            "Swift / iOS 配置不一致")
let schemeURL = project.appendingPathComponent("xcshareddata/xcschemes/EEGStudio.xcscheme")
let scheme = try XMLDocument(contentsOf: schemeURL)
let reference = try scheme.nodes(forXPath: "//BuildableReference/@BlueprintIdentifier")
try require(Set(reference.compactMap(\.stringValue)) == Set(targets), "共享 Scheme 的目标引用无效")
let info = try Data(contentsOf: root.appendingPathComponent("App/Info.plist"))
_ = try PropertyListSerialization.propertyList(from: info, options: [], format: nil)
print("通过：工程文件、应用和测试 targets、资源、Scheme、Info.plist。")
