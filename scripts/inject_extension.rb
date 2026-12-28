require 'xcodeproj'

project_path = 'Examples/WhisperAX/WhisperAX.xcodeproj'
project = Xcodeproj::Project.open(project_path)

main_target = project.targets.find { |t| t.name == 'WhisperAX' }
raise "Main target WhisperAX not found" unless main_target

main_config = main_target.build_configurations.find { |c| c.name == 'Release' } || main_target.build_configurations.first
proj_config = project.build_configurations.find { |c| c.name == 'Release' } || project.build_configurations.first

resolved_bid = begin
  main_target.resolved_build_setting('PRODUCT_BUNDLE_IDENTIFIER', true)['Release']
rescue StandardError
  nil
end
raw_bid = resolved_bid || main_config.build_settings['PRODUCT_BUNDLE_IDENTIFIER'] || proj_config&.build_settings&.[]('PRODUCT_BUNDLE_IDENTIFIER')
bundle_id = (raw_bid && !raw_bid.empty? && !raw_bid.include?('$(')) ? raw_bid : 'com.argmaxinc.WhisperAX'

host_deploy_target = main_config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] || proj_config&.build_settings&.[]('IPHONEOS_DEPLOYMENT_TARGET') || '16.0'
host_marketing_ver = main_config.build_settings['MARKETING_VERSION'] || proj_config&.build_settings&.[]('MARKETING_VERSION') || '1.0'
host_project_ver = main_config.build_settings['CURRENT_PROJECT_VERSION'] || proj_config&.build_settings&.[]('CURRENT_PROJECT_VERSION') || '1'
host_device_family = main_config.build_settings['TARGETED_DEVICE_FAMILY'] || proj_config&.build_settings&.[]('TARGETED_DEVICE_FAMILY') || '1,2'

puts "Host WhisperAX settings -> BundleID: #{bundle_id}, iOS: #{host_deploy_target}, Version: #{host_marketing_ver} (#{host_project_ver})"

app_group = project.main_group.find_subpath('WhisperAX', true)
pip_ref = app_group.new_file('SystemAudioPiPManager.swift')
main_target.source_build_phase.add_file_reference(pip_ref)

ext_target = project.new_target(:app_extension, 'BroadcastExtension', :ios, host_deploy_target)
ext_target.product_name = 'BroadcastExtension'
if ext_target.product_reference
  ext_target.product_reference.name = 'BroadcastExtension.appex'
  ext_target.product_reference.path = 'BroadcastExtension.appex'
end

ext_target.build_configurations.each do |config|
  config.build_settings['PRODUCT_NAME'] = 'BroadcastExtension'
  config.build_settings['PRODUCT_BUNDLE_IDENTIFIER'] = "#{bundle_id}.BroadcastExtension"
  config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = host_deploy_target
  config.build_settings['MARKETING_VERSION'] = host_marketing_ver
  config.build_settings['CURRENT_PROJECT_VERSION'] = host_project_ver
  config.build_settings['INFOPLIST_FILE'] = 'BroadcastExtension/Info.plist'
  config.build_settings['CODE_SIGN_ENTITLEMENTS'] = 'BroadcastExtension/BroadcastExtension.entitlements'
  config.build_settings['SWIFT_VERSION'] = '5.0'
  config.build_settings['TARGETED_DEVICE_FAMILY'] = host_device_family
  config.build_settings['GENERATE_INFOPLIST_FILE'] = 'NO'
  config.build_settings['SKIP_INSTALL'] = 'YES'
  config.build_settings['APPLICATION_EXTENSION_API_ONLY'] = 'YES'
end

ext_plist = 'Examples/WhisperAX/BroadcastExtension/Info.plist'
if File.exist?(ext_plist)
  system('/usr/libexec/PlistBuddy', '-c', 'Set :CFBundleIdentifier $(PRODUCT_BUNDLE_IDENTIFIER)', ext_plist)
  system('/usr/libexec/PlistBuddy', '-c', 'Set :CFBundleShortVersionString $(MARKETING_VERSION)', ext_plist)
  system('/usr/libexec/PlistBuddy', '-c', 'Set :CFBundleVersion $(CURRENT_PROJECT_VERSION)', ext_plist)
end

ext_group = project.main_group.new_group('BroadcastExtension', 'BroadcastExtension')
handler_ref = ext_group.new_file('SampleHandler.swift')
ext_target.source_build_phase.add_file_reference(handler_ref)

%w[ReplayKit AVFoundation].each do |fw|
  fw_ref = project.frameworks_group.new_file("System/Library/Frameworks/#{fw}.framework")
  ext_target.frameworks_build_phase.add_file_reference(fw_ref)
end

embed_phase = main_target.new_copy_files_build_phase('Embed App Extensions')
embed_phase.symbol_dst_subfolder_spec = :plug_ins
build_file = embed_phase.add_file_reference(ext_target.product_reference)
build_file.settings = { 'ATTRIBUTES' => ['RemoveHeadersOnCopy'] }
main_target.add_dependency(ext_target)

main_target.build_configurations.each do |config|
  config.build_settings['CODE_SIGN_ENTITLEMENTS'] = 'WhisperAX/WhisperAX.entitlements'
  config.build_settings['INFOPLIST_KEY_UIBackgroundModes'] = 'audio'
end

project.save

app_swift_path = 'Examples/WhisperAX/WhisperAX/WhisperAXApp.swift'
if File.exist?(app_swift_path)
  content = File.read(app_swift_path)
  unless content.include?('SystemAudioPiPManager')
    content.sub!(/(struct\s+WhisperAXApp\s*:\s*App\s*\{)/, "\\1\n    private let _pipAutoInit = SystemAudioPiPManager.shared")
    File.write(app_swift_path, content)
  end
end

puts "Successfully injected BroadcastExtension and PiP manager"
