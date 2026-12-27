require_relative "../lib/shared_actions_loader"

module SharedTestRunner
  # The digest-locked shared tests assume the release workflow is testflight.yaml. These are the only
  # places that name it; they are rewritten to ReleaseConfig::WORKFLOW so the checks stay meaningful
  # (an unrewritten `sub` would leave the "other workflow" cases testing the real workflow).
  SHARED_WORKFLOW = /\.github\/workflows\/testflight\.yaml|\.sub\("testflight",/
  NEEDS_REWRITE = %w[deployment_policy merge_verifier].freeze

  def self.run(name)
    app_root = File.expand_path("../..", __dir__)
    SharedActionsLoader.load!(app_root: app_root)
    ENV["SHARED_CI_TEST_APP_ROOT"] = app_root
    path = File.join(ENV.fetch("QTMLEAP_ACTIONS_ROOT"), "runtime/test/legacy", "#{name}_test.rb")
    return load(path) unless NEEDS_REWRITE.include?(name)

    source = File.read(path)
    raise "#{name}_test.rb no longer names testflight.yaml; drop its rewrite" unless source.match?(SHARED_WORKFLOW)

    # Read as text: the shared loader refuses a ReleaseConfig that something else has already loaded.
    config = File.read(File.join(app_root, "fastlane/lib/release_config.rb"))
    workflow = config[/^\s*WORKFLOW = "([^"]+)"/, 1] or raise "ReleaseConfig::WORKFLOW not found"
    stem = File.basename(workflow, ".yaml")
    source = source.gsub(SHARED_WORKFLOW) { |found| found.start_with?(".sub") ? ".sub(#{stem.inspect}," : workflow }
    # Unlike eval, a compiled sequence keeps `require_relative` working from the original location.
    RubyVM::InstructionSequence.compile(source, path, path).eval
  end
end
