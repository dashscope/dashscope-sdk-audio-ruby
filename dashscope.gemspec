# frozen_string_literal: true

require_relative 'lib/dashscope/support'

Gem::Specification.new do |s|
  s.name = 'dashscope'
  s.version = DashScope::Info::VERSION
  s.summary = 'Alibaba Cloud Model Studio (DashScope) speech SDK for Ruby'
  s.description = 'Real-time speech recognition, streaming TTS, Sambert synthesis, file transcription, ' \
                  'real-time voice conversation, full-duplex Live sessions and real-time translation; ' \
                  'zero third-party dependencies, capability-aligned with the official C# SDK.'
  s.authors = ['Bailian Voice Team']
  s.homepage = 'https://github.com/dashscope/dashscope-sdk-audio-ruby'
  s.license = 'Apache-2.0'
  s.required_ruby_version = '>= 3.0'
  s.files = Dir['lib/**/*.rb'] + Dir['bin/*'] + %w[README.md README_zh.md usage.md LICENSE NOTICE]
  s.require_paths = ['lib']
  s.executables = ['dashscope']
  s.bindir = 'bin'
  s.metadata = {
    'rubygems_mfa_required' => 'true',
    'source_code_uri' => 'https://github.com/dashscope/dashscope-sdk-audio-ruby',
    'changelog_uri' => 'https://github.com/dashscope/dashscope-sdk-audio-ruby/releases',
    'bug_tracker_uri' => 'https://github.com/dashscope/dashscope-sdk-audio-ruby/issues'
  }
end
