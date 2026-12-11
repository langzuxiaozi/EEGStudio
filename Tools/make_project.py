#!/usr/bin/env python3
"""可选：重建已提交的 .xcodeproj。运行工程不需要此脚本。"""
from pathlib import Path
import json
import xml.etree.ElementTree as ET

root = Path(__file__).resolve().parents[1]
objects = {}
references = {}


def ref(name):
    if name not in references:
        references[name] = f'{len(references) + 1:024X}'
    return references[name]


def add(key, isa, **fields):
    ident = ref(key)
    objects[ident] = dict(isa=isa, **fields)
    return ident


def render(value, depth=0):
    indent = "\t" * depth
    if isinstance(value, dict):
        return "{\n" + "".join(
            f"{indent}\t{render(k)} = {render(v, depth + 1)};\n" for k, v in value.items()
        ) + indent + "}"
    if isinstance(value, list):
        return "(\n" + "".join(f"{indent}\t{render(v, depth + 1)},\n" for v in value) + indent + ")"
    s = str(value)
    if s and s.isascii() and all(ch.isalnum() or ch in "._/" for ch in s):
        return s
    return json.dumps(s, ensure_ascii=False)


file_types = {".swift": "sourcecode.swift", ".plist": "text.plist.xml", ".edf": "file",
              ".txt": "text", ".md": "net.daringfireball.markdown"}
sections = {"App": ["AppDelegate.swift", "StudioViewController.swift", "Plots.swift", "Info.plist"],
            "Core": ["EDF.swift", "DataSource.swift", "RingBuffer.swift", "SignalProcessing.swift", "StreamProcessor.swift"],
            "Resources": ["S001R04.edf", "DATA_NOTICE.txt"],
            "Tests": ["CoreTests.swift"]}
path_refs = {}
for folder, names in sections.items():
    children = []
    for name in names:
        children.append(add("file " + name, "PBXFileReference", lastKnownFileType=file_types[Path(name).suffix],
                            path=name, sourceTree="<group>"))
        path_refs[name] = children[-1]
    add(folder, "PBXGroup", path=folder, sourceTree="<group>", children=children)
readme = add("Readme", "PBXFileReference", lastKnownFileType=file_types[".md"], path="README.md", sourceTree="<group>")
app_product = add("AppProduct", "PBXFileReference", explicitFileType="wrapper.application",
                  path="EEGStudio.app", sourceTree="BUILT_PRODUCTS_DIR")
test_product = add("TestProduct", "PBXFileReference", explicitFileType="wrapper.cfbundle",
                   path="EEGStudioTests.xctest", sourceTree="BUILT_PRODUCTS_DIR")
products = add("Products", "PBXGroup", name="Products", sourceTree="<group>",
               children=[app_product, test_product])
main = add("Main", "PBXGroup", children=[*(ref(x) for x in sections), readme, products], sourceTree="<group>")


def phase(key, isa, filenames=()):
    files = [add(key + " " + name, "PBXBuildFile", fileRef=path_refs[name]) for name in filenames]
    return add(key, "PBX" + isa + "BuildPhase", buildActionMask=2147483647,
               files=files, runOnlyForDeploymentPostprocessing=0)


app_sources = phase("AppSources", "Sources", [name for k in ("App", "Core") for name in sections[k] if name.endswith(".swift")])
app_frameworks = phase("AppFrameworks", "Frameworks")
app_phases = [app_sources, app_frameworks, phase("AppResources", "Resources", sections["Resources"])]
test_phases = [phase("TestSources", "Sources", sections["Tests"]), phase("TestFrameworks", "Frameworks")]

# 工程没有 App Intents，跳过对应的元数据提取任务。
project_settings = dict(ALWAYS_SEARCH_USER_PATHS="NO", CLANG_ENABLE_MODULES="YES", SDKROOT="iphoneos",
                        IPHONEOS_DEPLOYMENT_TARGET="15.0", SWIFT_VERSION="6.0",
                        SWIFT_STRICT_CONCURRENCY="complete", CODE_SIGN_STYLE="Automatic",
                        LM_SKIP_METADATA_EXTRACTION="YES",
                        TARGETED_DEVICE_FAMILY="1,2")
app_settings = dict(PRODUCT_NAME="EEGStudio", PRODUCT_BUNDLE_IDENTIFIER="com.eegstudio.demo",
                    GENERATE_INFOPLIST_FILE="NO", INFOPLIST_FILE="App/Info.plist",
                    LD_RUNPATH_SEARCH_PATHS=["$(inherited)", "@executable_path/Frameworks"])
# 当前 Xcode 的 iOS XCTest 支持库从 iOS 17 起可链接。App 继续继承工程设置中的 iOS 15。
test_settings = dict(PRODUCT_NAME="EEGStudioTests", PRODUCT_BUNDLE_IDENTIFIER="com.eegstudio.demo.tests",
                     IPHONEOS_DEPLOYMENT_TARGET="17.0",
                     GENERATE_INFOPLIST_FILE="YES", BUNDLE_LOADER="$(TEST_HOST)",
                     TEST_HOST="$(BUILT_PRODUCTS_DIR)/EEGStudio.app/EEGStudio",
                     LD_RUNPATH_SEARCH_PATHS=["$(inherited)", "@executable_path/Frameworks", "@loader_path/Frameworks"])


def configurations(which, base, debug=None, release=None):
    configs = []
    for name, extra in [("Debug", debug), ("Release", release)]:
        configs.append(add(f"{which} {name}", "XCBuildConfiguration", name=name, buildSettings=base | (extra or {})))
    return add(which + " config", "XCConfigurationList", buildConfigurations=configs,
               defaultConfigurationIsVisible=0, defaultConfigurationName="Release")


proj_conf = configurations("Project", project_settings,
                           dict(SWIFT_OPTIMIZATION_LEVEL="-Onone", DEBUG_INFORMATION_FORMAT="dwarf",
                                ENABLE_TESTABILITY="YES", ONLY_ACTIVE_ARCH="YES",
                                SWIFT_ACTIVE_COMPILATION_CONDITIONS="DEBUG"),
                           dict(SWIFT_COMPILATION_MODE="wholemodule", DEBUG_INFORMATION_FORMAT="dwarf-with-dsym"))
app_conf = configurations("App", app_settings)
test_conf = configurations("Tests", test_settings)
app = add("AppTarget", "PBXNativeTarget", buildConfigurationList=app_conf, buildPhases=app_phases,
          buildRules=[], dependencies=[], name="EEGStudio", productName="EEGStudio", productReference=app_product,
          productType="com.apple.product-type.application")
proxy = add("App proxy", "PBXContainerItemProxy", containerPortal=ref("Project"), proxyType=1,
            remoteGlobalIDString=app, remoteInfo="EEGStudio")
dependency = add("Test dependency", "PBXTargetDependency", target=app, targetProxy=proxy)
tests = add("TestTarget", "PBXNativeTarget", buildConfigurationList=test_conf, buildPhases=test_phases,
            buildRules=[], dependencies=[dependency], name="EEGStudioTests", productName="EEGStudioTests",
            productReference=test_product, productType="com.apple.product-type.bundle.unit-test")

# App 的 UIKit 布局依赖 SnapKit。用 productRef 链接 SwiftPM 产品，保留 Core 的独立构建入口。
snapkit = add("SnapKit package", "XCRemoteSwiftPackageReference", repositoryURL="https://github.com/SnapKit/SnapKit.git",
              requirement=dict(kind="upToNextMajorVersion", minimumVersion="6.0.0"))
snapkit_product = add("SnapKit product", "XCSwiftPackageProductDependency", package=snapkit, productName="SnapKit")
snapkit_framework = add("SnapKit in Frameworks", "PBXBuildFile", productRef=snapkit_product)
objects[app]["packageProductDependencies"] = [snapkit_product]
objects[app_frameworks]["files"].append(snapkit_framework)

project = add("Project", "PBXProject",
              attributes=dict(LastSwiftUpdateCheck=1600, LastUpgradeCheck=1600,
                              TargetAttributes={app: dict(CreatedOnToolsVersion="16.0"),
                                                tests: dict(CreatedOnToolsVersion="16.0", TestTargetID=app)}),
              buildConfigurationList=proj_conf, compatibilityVersion="Xcode 14.0", developmentRegion="en",
              hasScannedForEncodings=0, knownRegions=["en", "Base"], mainGroup=main,
              productRefGroup=products, projectDirPath="", projectRoot="", targets=[app, tests], packageReferences=[snapkit])
bundle = root / "EEGStudio.xcodeproj"
scheme_dir = bundle / "xcshareddata/xcschemes"
scheme_dir.mkdir(parents=True, exist_ok=True)
header = "// !$*UTF8*$!\n"
(bundle / "project.pbxproj").write_text(header + render(dict(
    archiveVersion=1, classes={}, objectVersion=56, objects=objects, rootObject=project
)) + "\n", encoding="utf-8")


def buildable(parent, test=False):
    return ET.SubElement(parent, "BuildableReference", BuildableIdentifier="primary",
                         BlueprintIdentifier=tests if test else app,
                         BuildableName="EEGStudioTests.xctest" if test else "EEGStudio.app",
                         BlueprintName="EEGStudioTests" if test else "EEGStudio",
                         ReferencedContainer="container:EEGStudio.xcodeproj")


scheme = ET.Element("Scheme", LastUpgradeVersion="1600", version="1.7")
build = ET.SubElement(scheme, "BuildAction", parallelizeBuildables="YES", buildImplicitDependencies="YES")
entries = ET.SubElement(build, "BuildActionEntries")
for test in (False, True):
    buildable(ET.SubElement(entries, "BuildActionEntry", buildForTesting="YES",
                           **{f"buildFor{action}": "NO" if test else "YES"
                              for action in ("Running", "Profiling", "Archiving", "Analyzing")}), test)
debugger = dict(selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB",
                selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB")
test_action = ET.SubElement(scheme, "TestAction", buildConfiguration="Debug",
                            shouldUseLaunchSchemeArgsEnv="YES", **debugger)
buildable(ET.SubElement(ET.SubElement(test_action, "Testables"), "TestableReference", skipped="NO"), True)
launch = ET.SubElement(scheme, "LaunchAction", buildConfiguration="Debug", launchStyle="0",
                       useCustomWorkingDirectory="NO", ignoresPersistentStateOnLaunch="NO",
                       debugDocumentVersioning="YES", **debugger)
buildable(ET.SubElement(launch, "BuildableProductRunnable", runnableDebuggingMode="0"))
profile = ET.SubElement(scheme, "ProfileAction", buildConfiguration="Release",
                        shouldUseLaunchSchemeArgsEnv="YES", useCustomWorkingDirectory="NO")
buildable(ET.SubElement(profile, "BuildableProductRunnable", runnableDebuggingMode="0"))
ET.SubElement(scheme, "AnalyzeAction", buildConfiguration="Debug")
ET.SubElement(scheme, "ArchiveAction", buildConfiguration="Release", revealArchiveInOrganizer="YES")
ET.indent(scheme, space="  ")
ET.ElementTree(scheme).write(scheme_dir / "EEGStudio.xcscheme", encoding="utf-8", xml_declaration=True)
