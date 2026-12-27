# Checks the exported IPA before it may be uploaded: the app and its packet tunnel must carry the
# expected identifiers, build number, matching marketing version and signing team.
require "open3"
require "tmpdir"
require_relative "release_config"

module TestflightIpa
  class Error < StandardError; end

  APP_PATH = "Payload/#{ReleaseConfig::APP_TARGET}.app"
  # Path inside the IPA => bundle identifier.
  BUNDLES = ReleaseConfig::TARGETS.to_h do |target, identifier|
    path = target == ReleaseConfig::APP_TARGET ? APP_PATH : "#{APP_PATH}/PlugIns/#{target}.appex"
    [path, identifier]
  end.freeze

  module_function

  def verify!(ipa_path, build_number:)
    raise Error, "The build produced no IPA" unless ipa_path && File.file?(ipa_path)

    Dir.mktmpdir("testflight-ipa-") do |directory|
      capture("/usr/bin/unzip", "-q", ipa_path, "-d", directory)
      versions = BUNDLES.map do |path, identifier|
        verify_bundle!(File.join(directory, path), path: path, identifier: identifier, build_number: build_number.to_s)
      end
      raise Error, "Marketing versions differ: #{versions.join(', ')}" unless versions.uniq.length == 1
    end
  end

  # Returns the bundle's marketing version.
  def verify_bundle!(bundle, path:, identifier:, build_number:)
    raise Error, "#{path} is missing from the IPA" unless File.directory?(bundle)

    expect!(path, "CFBundleIdentifier", identifier, info(bundle, "CFBundleIdentifier"))
    expect!(path, "CFBundleVersion", build_number, info(bundle, "CFBundleVersion"))
    version = info(bundle, "CFBundleShortVersionString")
    raise Error, "#{path}: CFBundleShortVersionString is empty" if version.empty?

    team = capture("/usr/bin/codesign", "-dvv", bundle)[/^TeamIdentifier=(.*)$/, 1]
    expect!(path, "TeamIdentifier", ReleaseConfig::TEAM_ID, team)
    version
  end

  def info(bundle, key)
    capture("/usr/bin/plutil", "-extract", key, "raw", "-o", "-", File.join(bundle, "Info.plist")).strip
  end

  def expect!(path, name, expected, actual)
    raise Error, "#{path}: #{name} is #{actual.inspect}, expected #{expected.inspect}" unless actual == expected
  end

  def capture(*command)
    output, status = Open3.capture2e(*command)
    raise Error, "#{File.basename(command.first)} failed for #{File.basename(command.last)}" unless status.success?

    output
  end
end
