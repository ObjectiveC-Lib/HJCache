Pod::Spec.new do |s|
  s.name         = 'HJCache'
  s.version      = '3.1.0'
  
  s.ios.deployment_target = '15.0'
  
  s.summary      = 'High performance cache framework for iOS'
  s.homepage     = 'https://github.com/ObjectiveC-Lib/HJCache'
  s.source       = { :git => 'https://github.com/ObjectiveC-Lib/HJCache.git', :tag => s.version }
  s.license      = { :type => 'MIT', :file => 'LICENSE' }
  s.author       = { 'navy' => 'lzxy169@gmail.com' }
  
  s.requires_arc = true
  s.frameworks   = 'UIKit', 'CoreFoundation', 'QuartzCore'
  
  s.source_files = 'HJCache/Core/HJCache.h'
  s.default_subspec = 'Core'
  
  s.subspec 'Core' do |core|
    core.source_files = 'HJCache/Core/*.{h,m}', 'HJCache/PrivateHeaders/*.h'
    core.private_header_files = 'HJCache/PrivateHeaders/*.h'
    core.resource_bundles = { 'HJCache_Privacy' => 'HJCache/Core/PrivacyInfo.xcprivacy' }
  end
  
  s.subspec 'Default' do |default|
    default.source_files = 'HJCache/Default/*.{h,m}'
    default.framework = 'Photos', 'AVFoundation', 'ImageIO', 'UniformTypeIdentifiers'
    default.dependency 'HJCache/Core'
    default.resource_bundles = { 'HJCacheDefault_Privacy' => 'HJCache/Default/PrivacyInfo.xcprivacy' }
  end
  
  s.subspec 'SDBridge' do |sdbridge|
    sdbridge.source_files = 'HJCache/SDBridge/*.{h,m}'
    sdbridge.dependency 'HJCache/Core'
    sdbridge.dependency 'SDWebImage', '~> 5.4' # the same minimum as Package.swift (from: 5.4.0): sd_extendedObject
  end
end
