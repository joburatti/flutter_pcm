Pod::Spec.new do |s|
  s.name             = 'flutter_pcm'
  s.version          = '0.0.1'
  s.summary          = 'Plays raw PCM audio by pull'
  s.description      = 'Plays raw PCM audio by pull: the output device asks Dart for blocks of float32 stereo samples at its own rate.'
  s.homepage         = 'https://github.com/joburatti/flutter_pcm'
  s.license          = { :type => 'LGPL-3.0', :file => '../LICENSE' }
  s.author           = { 'Johan Buratti' => 'johan@johanburatti.se' }
  s.source           = { :path => '.' }
  s.source_files = 'flutter_pcm/Sources/flutter_pcm/**/*.swift'

  s.ios.dependency 'Flutter'
  s.osx.dependency 'FlutterMacOS'

  s.ios.deployment_target = '15.0'
  s.osx.deployment_target = '12.0'

  s.frameworks = 'AVFoundation', 'AudioToolbox', 'Accelerate'
  
  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
end
