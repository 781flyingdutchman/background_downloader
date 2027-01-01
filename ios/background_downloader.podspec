#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint background_downloader.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'background_downloader'
  s.version          = '9.8.1'
  s.summary          = 'A multi-platform background file downloader and uploader.'
  s.description      = <<-DESC
A multi-platform background file downloader and uploader. Define the task, enqueue and monitor progress.
                       DESC
  s.homepage         = 'https://github.com/781flyingdutchman/background_downloader'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Candidus LLC' => 'bram@candidus.net' }
  s.source           = { :path => '.' }
  s.source_files = 'background_downloader/Sources/background_downloader/**/*.swift'
  s.dependency 'Flutter'
  s.platform = :ios, '14.0'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'
  s.library = 'sqlite3'
  s.resource_bundles = {'background_downloader_privacy' => ['background_downloader/Sources/background_downloader/PrivacyInfo.xcprivacy']}
end
