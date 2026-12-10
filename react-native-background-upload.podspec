require "json"

package = JSON.parse(File.read(File.join(__dir__, "package.json")))

Pod::Spec.new do |s|
  s.name = package["name"]
  s.version = package["version"]
  s.license = { type: "MIT" }
  s.homepage = "https://github.com/openspacelabs/react-native-background-upload"
  s.authors = package["author"]
  s.summary = package["description"]
  s.source = {
    git: "https://github.com/openspacelabs/react-native-background-upload.git",
    tag: "v#{s.version}"
  }

  s.source_files = "ios/**/*.{h,m,mm,swift}"
  s.exclude_files = ["ios/Package.swift", "ios/Tests/**", "ios/.build/**", "ios/.swiftpm/**"]
  s.private_header_files = "ios/RNFileUploader.h"
  s.public_header_files = "ios/RNBGUCatchException.h"

  s.platform = :ios, "15.1"
  s.swift_version = "5.0"
  s.pod_target_xcconfig = { "DEFINES_MODULE" => "YES" }

  install_modules_dependencies(s)
end
