Pod::Spec.new do |s|
  s.name             = 'frek_video'
  s.version          = '0.1.0'
  s.summary          = 'VideoToolbox decoding for Frek Remote.'
  s.description      = 'Decodes H.264/H.265 access units with VTDecompressionSession and presents them through a Flutter texture.'
  s.homepage         = 'https://frek.org'
  s.license          = { :type => 'MIT' }
  s.author           = { 'frek.org' => 'dev@frek.org' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'FlutterMacOS'
  s.platform = :osx, '12.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.swift_version = '5.0'
end
