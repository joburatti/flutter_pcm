Pod::Spec.new do |s|
  s.name             = 'test_hooks'
  s.version          = '0.0.1'
  s.summary          = "Native hooks for the example's integration tests"
  s.description      = "Native hooks for the example's integration tests"
  s.homepage         = 'http://none'
  s.license          = { :type => 'LGPL-3.0' }
  s.author           = { 'flutter_pcm' => 'none' }
  s.source           = { :path => '.' }
  s.source_files = 'test_hooks/Sources/test_hooks/**/*.swift'

  s.dependency 'Flutter'
  s.ios.deployment_target = '15.0'
  s.frameworks = 'AVFoundation'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
end
