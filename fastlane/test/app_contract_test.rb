require_relative "test_helper"
require_relative "../lib/release_config"
require_relative "../lib/testflight_ipa"
require_relative "../lib/shared_actions_loader"
require_relative "../../scripts/verify_testflight_merge"
require "yaml"
require "digest"

ROOT = File.expand_path("../..", __dir__)
FASTFILE = File.join(ROOT, "fastlane/Fastfile")

def workflow(name)
  YAML.safe_load(File.read(File.join(ROOT, ".github/workflows", name)), aliases: false)
end

def deploy_job
  workflow("deployment.yaml").fetch("jobs").fetch("deploy")
end

module SharedValues
  MATCH_PROVISIONING_PROFILE_MAPPING = :mapping
end

class UserError < StandardError; end

module UI
  def self.user_error!(message) = raise(UserError, message)
end

def committed_build
  File.read(File.join(ROOT, "Interceptor.xcodeproj/project.pbxproj")).scan(/CURRENT_PROJECT_VERSION = (\d+);/).flatten.map(&:to_i).max
end

# Stands in for unzip, plutil and codesign: the "IPA" holds whatever the fake build produced.
module FakeIpaTools
  class << self
    attr_accessor :bundles

    def run(*command)
      case File.basename(command.first)
      when "unzip"
        bundles.each do |path, values|
          FileUtils.mkdir_p(File.join(command.last, path))
          File.write(File.join(command.last, path, "Info.plist"), JSON.generate(values))
        end
        ""
      when "plutil"
        JSON.parse(File.read(command.last)).fetch(command[2]) { raise TestflightIpa::Error, "plutil failed" }
      when "codesign"
        "Format=app bundle\nTeamIdentifier=#{JSON.parse(File.read(File.join(command.last, 'Info.plist'))).fetch('team')}\n"
      end
    end
  end
end

TestflightIpa.define_singleton_method(:capture) { |*command| FakeIpaTools.run(*command) }

IPA_DIRECTORY = Dir.mktmpdir("contract-ipa-")
at_exit { FileUtils.remove_entry(IPA_DIRECTORY) }

def built_bundles(build)
  TestflightIpa::BUNDLES.transform_values do |identifier|
    { "CFBundleIdentifier" => identifier, "CFBundleVersion" => build, "CFBundleShortVersionString" => "1.1.0",
      "team" => ReleaseConfig::TEAM_ID }
  end
end

# Stands in for the fastlane DSL: records every action instead of performing it.
class FakeFastlane
  attr_reader :lanes, :calls, :output, :secrets_at_build

  def initialize(latest_build: 0, mapping: {}, tamper: nil)
    @tamper = tamper
    @latest_build = latest_build
    @mapping = mapping
    @lanes = {}
    @calls = []
    @output = []
    instance_eval(File.read(FASTFILE), FASTFILE)
  end

  def default_platform(_) = nil
  def desc(_) = nil
  def platform(_) = yield
  def lane(name, &block) = @lanes[name] = block
  def puts(line) = @output << line
  def lane_context = { SharedValues::MATCH_PROVISIONING_PROFILE_MAPPING => @mapping }

  def setup_ci = record(:setup_ci)
  def app_store_connect_api_key(**options) = record(:app_store_connect_api_key, options, :api_key)
  def match(**options) = record(:match, options)
  def update_code_signing_settings(**options) = record(:update_code_signing_settings, options)
  def latest_testflight_build_number(**options) = record(:latest_testflight_build_number, options, @latest_build)
  def upload_to_testflight(**options) = record(:upload_to_testflight, options)

  def build_app(**options)
    @secrets_at_build = ENV.keys.grep(/\A(TESTFLIGHT|MATCH)_/)
    record(:build_app, options)
    FakeIpaTools.bundles = built_bundles(options[:xcargs][/CURRENT_PROJECT_VERSION=(\d+)/, 1])
    @tamper&.call(FakeIpaTools.bundles)
    File.join(IPA_DIRECTORY, "Interceptor.ipa").tap { |path| File.write(path, "ipa") }
  end

  def record(name, options = {}, result = nil)
    @calls << [name, options]
    result
  end

  def options(name) = @calls.assoc(name)&.last
  def beta = instance_exec(&@lanes.fetch(:beta))
end

def release_environment(overrides = {})
  {
    "GITHUB_ACTIONS" => "true",
    "RUNNER_TEMP" => "/tmp/runner",
    "TESTFLIGHT_ASC_KEY_ID" => "ABCDE12345",
    "TESTFLIGHT_ASC_ISSUER_ID" => "69a6de70-03db-47e3-e053-5b8c7c11a4d1",
    "TESTFLIGHT_ASC_KEY_CONTENT" => "-----BEGIN PRIVATE KEY-----\nfake\n-----END PRIVATE KEY-----\n",
    "TESTFLIGHT_MATCH_PASSWORD" => "password",
    "MATCH_PASSWORD" => "password",
    "MATCH_GIT_TOKEN" => "token"
  }.merge(overrides)
end

# Runs the real lane body against the fake. The environment is restored afterwards.
def run_beta(environment: {}, **fake)
  with_environment(release_environment(environment)) do
    FakeFastlane.new(**fake).tap(&:beta)
  end
end

check "the Fastfile exposes only the beta lane" do
  assert FakeFastlane.new.lanes.keys == [:beta]
end

check "beta runs setup, signing, build and upload in order" do
  names = run_beta.calls.map(&:first)
  assert names == %i[setup_ci app_store_connect_api_key match update_code_signing_settings
                     update_code_signing_settings latest_testflight_build_number build_app upload_to_testflight], names.inspect
end

check "beta refuses to run outside GitHub Actions before calling any action" do
  [nil, "false"].each do |value|
    fake = FakeFastlane.new
    error = with_environment(release_environment("GITHUB_ACTIONS" => value)) { error_of(UserError) { fake.beta } }
    assert error && fake.calls.empty?, "ran with GITHUB_ACTIONS=#{value.inspect}"
  end
end

check "match is read-only, covers every signed target and authenticates with a masked header" do
  fake = run_beta
  options = fake.options(:match)
  assert options[:readonly] == true && options[:type] == "appstore"
  assert options[:app_identifier] == ReleaseConfig::TARGETS.values
  assert options[:git_url] == ReleaseConfig::MATCH_GIT_URL && options[:team_id] == ReleaseConfig::TEAM_ID
  authorization = ["x-access-token:token"].pack("m0")
  assert options[:git_basic_authorization] == authorization
  assert fake.output == ["::add-mask::#{authorization}"]
end

check "the ASC key is accepted as PEM or base64" do
  assert run_beta.options(:app_store_connect_api_key)[:is_key_content_base64] == false
  encoded = run_beta(environment: { "TESTFLIGHT_ASC_KEY_CONTENT" => "ZmFrZQ==" })
  assert encoded.options(:app_store_connect_api_key)[:is_key_content_base64] == true
end

check "each shipped target is signed manually with its own profile" do
  fake = run_beta(mapping: { ReleaseConfig::APP_IDENTIFIER => "custom profile" })
  signing = fake.calls.filter_map { |name, options| options if name == :update_code_signing_settings }
  assert signing.map { |options| options[:targets] } == ReleaseConfig::TARGETS.keys.map { |target| [target] }
  assert signing.all? { |options| options[:use_automatic_signing] == false && options[:build_configurations] == ["Release"] }
  expected = { "jp.qleap.intrcptr" => "custom profile",
               "jp.qleap.intrcptr.packet-tunnel" => "match AppStore jp.qleap.intrcptr.packet-tunnel" }
  assert signing.map { |options| options[:profile_name] } == expected.values
  export = fake.options(:build_app)[:export_options]
  assert export == { signingStyle: "manual", teamID: ReleaseConfig::TEAM_ID, provisioningProfiles: expected }
end

check "the build number exceeds TestFlight, the committed project number and the pre-CI minimum" do
  floor = [committed_build, ReleaseConfig::MINIMUM_BUILD].max
  { 0 => floor + 1, ReleaseConfig::MINIMUM_BUILD => floor + 1, (floor + 5).to_s => floor + 6 }.each do |latest, expected|
    fake = run_beta(latest_build: latest)
    assert fake.options(:latest_testflight_build_number)[:initial_build_number] == ReleaseConfig::MINIMUM_BUILD
    xcargs = fake.options(:build_app)[:xcargs].split
    assert xcargs.include?("CURRENT_PROJECT_VERSION=#{expected}"), "latest #{latest.inspect}: #{xcargs}"
  end
end

check "the build reuses the resolved packages without netrc or release secrets" do
  fake = run_beta
  options = fake.options(:build_app)
  %w[-onlyUsePackageVersionsFromResolvedFile -skipPackagePluginValidation -skipMacroValidation].each do |flag|
    assert options[:xcargs].include?(flag), flag
  end
  assert !options[:xcargs].include?("netrc")
  assert options[:use_system_scm] == true && options[:disable_package_automatic_updates] == true
  assert options[:skip_package_dependencies_resolution] == true
  assert options[:cloned_source_packages_path] == "/tmp/runner/SourcePackages"
  assert fake.secrets_at_build == [], fake.secrets_at_build.inspect
end

check "only the verified IPA is uploaded, and the lane waits for processing" do
  options = run_beta.options(:upload_to_testflight)
  assert options == { api_key: :api_key, ipa: File.join(IPA_DIRECTORY, "Interceptor.ipa"), **ReleaseConfig::UPLOAD }, options.inspect
end

check "an IPA that fails any identity check is never uploaded" do
  app, tunnel = TestflightIpa::BUNDLES.keys
  assert [app, tunnel] == ["Payload/Interceptor.app", "Payload/Interceptor.app/PlugIns/PacketTunnel.appex"]
  cases = { "missing extension" => ->(b) { b.delete(tunnel) }, "differing versions" => ->(b) { b[tunnel]["CFBundleShortVersionString"] = "1.0" } }
  [app, tunnel].each do |path|
    { "CFBundleIdentifier" => "jp.qleap.other", "CFBundleVersion" => "1", "CFBundleShortVersionString" => "",
      "team" => "not set" }.each do |key, value|
      cases["#{path} #{key}"] = ->(b) { b[path][key] = value }
    end
    cases["#{path} without a version"] = ->(b) { b[path].delete("CFBundleShortVersionString") }
  end
  cases.each do |name, tamper|
    fake = FakeFastlane.new(tamper: tamper)
    error = with_environment(release_environment) { error_of(TestflightIpa::Error) { fake.beta } }
    assert error, "accepted: #{name}"
    assert fake.options(:upload_to_testflight).nil?, "uploaded: #{name}"
  end
end

check "only the first attempt of a develop or master push deploys, on the hosted Xcode 27 runner" do
  deployment = workflow("deployment.yaml")
  triggers = deployment.fetch("on") { deployment.fetch(true) }
  assert triggers.keys.sort == %w[push workflow_dispatch]
  assert triggers.dig("push", "branches") == %w[develop master]
  assert deployment.fetch("jobs").keys.sort == %w[deploy fixture verify]
  job = deploy_job
  assert job.fetch("if") == "github.event_name == 'push' && github.run_attempt == 1"
  assert job.fetch("runs-on") == "xcode-27" && job.fetch("environment") == "testflight"
  assert job.fetch("permissions") == { "contents" => "read" }
  assert job.fetch("steps").none? { |step| step["uses"]&.start_with?("qtmleap/actions/") }
end

check "a secret-free job verifies the merge before the deploy job builds that commit" do
  verify = workflow("deployment.yaml").fetch("jobs").fetch("verify")
  assert verify.fetch("name") == "Verify merge" && verify.fetch("runs-on") == "ubuntu-latest"
  assert verify.fetch("if") == "github.event_name == 'push' && github.run_attempt == 1"
  assert verify.fetch("permissions") == { "contents" => "read", "pull-requests" => "read", "actions" => "read" }
  assert !verify.key?("environment") && !verify.to_s.include?("secrets.")
  assert verify.fetch("outputs").keys.sort == %w[pr_number sha]
  assert verify.fetch("steps").last.fetch("run") == "ruby scripts/verify_testflight_merge.rb"
  assert deploy_job.fetch("needs") == "verify"
  assert deploy_job.fetch("steps").first.dig("with", "ref") == "${{ needs.verify.outputs.sha }}"
end

check "packages are resolved and the netrc removed before the build step" do
  steps = deploy_job.fetch("steps")
  resolve = steps.index { |step| step["name"] == "Resolve private package dependencies" }
  build = steps.index { |step| step["run"] == "bundle exec fastlane ios beta" }
  assert resolve && build && resolve < build
  script = steps[resolve].fetch("run")
  command = script.index("xcodebuild -resolvePackageDependencies")
  assert command && script.rindex('rm -f "$HOME/.netrc"') > command, "netrc must be removed after resolution"
  assert script.include?("trap 'rm -f \"$HOME/.netrc\"' EXIT")
  ['-clonedSourcePackagesDirPath "$RUNNER_TEMP/SourcePackages"', "-onlyUsePackageVersionsFromResolvedFile",
   "-packageAuthorizationProvider netrc", "-skipPackagePluginValidation", "-skipMacroValidation"].each do |flag|
    assert script.include?(flag), flag
  end
  assert steps.drop(resolve + 1).none? { |step| step.to_s.include?("quantumleap-token") }
end

PUSHED = {
  "GITHUB_EVENT_NAME" => "push", "GITHUB_RUN_ATTEMPT" => "1", "GITHUB_REF" => "refs/heads/develop",
  "GITHUB_SHA" => MERGE, "GITHUB_REPOSITORY" => ReleaseConfig::REPOSITORY
}.freeze

# The state of GitHub after an ordinary pull request merge into develop.
class FakeGithub
  attr_accessor :parents, :pulls, :runs, :jobs, :tip

  def initialize
    repo = { "full_name" => ReleaseConfig::REPOSITORY }
    @parents = [BEFORE, HEAD]
    @tip = MERGE
    @pulls = [{ "number" => 7, "merge_commit_sha" => MERGE, "merged_at" => "2026-12-27T00:00:00Z",
                "base" => { "ref" => "develop", "repo" => repo }, "head" => { "sha" => HEAD, "repo" => repo } }]
    @runs = []
    @jobs = {}
    ReleaseConfig::REQUIRED.each.with_index(1) { |(path, names), id| add_run(path, names, "id" => id) }
  end

  # A green pull_request run of `path` with these jobs, unless `overrides` says otherwise.
  def add_run(path, names, overrides = {})
    run = { "id" => 100 + runs.length, "path" => path, "event" => "pull_request", "head_sha" => HEAD,
            "run_number" => 1, "run_attempt" => 1, "status" => "completed", "conclusion" => "success",
            "pull_requests" => [{ "number" => 7 }] }.merge(overrides)
    runs << run
    jobs[run["id"]] = names.map { |name| { "name" => name, "status" => "completed", "conclusion" => "success" } }
    run
  end

  def get(path)
    case path
    when %r{/git/commits/#{MERGE}\z} then { "parents" => parents.map { |sha| { "sha" => sha } } }
    when %r{/pulls\?state=closed&base=develop&} then pulls
    when %r{/actions/runs\?head_sha=#{HEAD}&per_page=100&page=(\d+)\z} then page("workflow_runs", runs, $1)
    when %r{/actions/runs/(\d+)/jobs\?filter=latest&per_page=100&page=(\d+)\z} then page("jobs", jobs.fetch(Integer($1)), $2)
    when %r{/git/ref/heads/develop\z} then { "object" => { "sha" => tip } }
    else raise "unexpected request #{path}"
    end
  end

  private

  def page(key, items, number)
    { "total_count" => items.length, key => items.each_slice(100).to_a.fetch(Integer(number) - 1, []) }
  end
end

def verify_merge(env: {}, event: {}, api: FakeGithub.new)
  payload = { "ref" => "refs/heads/develop", "before" => BEFORE, "after" => MERGE, "forced" => false,
              "created" => false, "deleted" => false }.merge(event)
  TestflightMergeVerifier.new(env: PUSHED.merge(env), event: payload, api: api, pause: ->(_) {}).call
end

check "a new PR merge with passing checks is verified" do
  assert verify_merge == { "sha" => MERGE, "pr_number" => 7 }
end

check "other events, reruns, refs and rewritten pushes are rejected" do
  [{ env: { "GITHUB_EVENT_NAME" => "workflow_dispatch" } }, { env: { "GITHUB_RUN_ATTEMPT" => "2" } },
   { env: { "GITHUB_REF" => "refs/heads/feature" } }, { env: { "GITHUB_REPOSITORY" => "someone/fork" } },
   { event: { "forced" => true } }, { event: { "created" => true } }, { event: { "deleted" => true } },
   { event: { "forced" => nil } }, { event: { "after" => OTHER } }, { event: { "before" => OTHER } }].each do |input|
    assert error_of(TestflightMergeVerifier::Error) { verify_merge(**input) }, "accepted #{input}"
  end
end

check "anything but the merge of a same-repository pull request at the live tip is rejected" do
  {
    "single parent" => ->(g) { g.parents = [BEFORE] },
    "octopus merge" => ->(g) { g.parents = [BEFORE, HEAD, OTHER] },
    "other first parent" => ->(g) { g.parents = [OTHER, HEAD] },
    "other merged head" => ->(g) { g.parents = [BEFORE, OTHER] },
    "no pull request" => ->(g) { g.pulls = [] },
    "closed without merge" => ->(g) { g.pulls[0]["merged_at"] = nil },
    "other merge commit" => ->(g) { g.pulls[0]["merge_commit_sha"] = OTHER },
    "other base" => ->(g) { g.pulls[0]["base"]["ref"] = "master" },
    "fork" => ->(g) { g.pulls[0]["head"]["repo"] = { "full_name" => "someone/fork" } },
    "moved branch" => ->(g) { g.tip = OTHER }
  }.each do |name, change|
    github = FakeGithub.new.tap(&change)
    assert error_of(TestflightMergeVerifier::Error) { verify_merge(api: github) }, "accepted #{name}"
  end
end

def rejected?(github) = !error_of(TestflightMergeVerifier::Error) { verify_merge(api: github) }.nil?

WORKFLOW_PATH, JOB_NAMES = ReleaseConfig::REQUIRED.first

check "the required workflow run and each required job in it must have succeeded" do
  unsuccessful = [{ "conclusion" => "failure" }, { "conclusion" => "skipped" }, { "conclusion" => "cancelled" },
                  { "conclusion" => nil, "status" => "in_progress" }]
  unsuccessful.each do |change|
    assert rejected?(FakeGithub.new.tap { |g| g.runs[0].merge!(change) }), "accepted run #{change}"
  end
  JOB_NAMES.each_index do |index|
    (unsuccessful + [{ "name" => "Other" }]).each do |change|
      github = FakeGithub.new.tap { |g| g.jobs[g.runs[0]["id"]][index].merge!(change) }
      assert rejected?(github), "accepted job #{index} #{change}"
    end
  end
end

check "another workflow with the same job names does not count" do
  other = ".github/workflows/unrelated.yaml"
  only = FakeGithub.new.tap do |g|
    g.runs.clear
    g.add_run(other, JOB_NAMES)
  end
  assert rejected?(only), "accepted an unrelated workflow alone"
  masking = FakeGithub.new.tap do |g|
    g.runs[0]["conclusion"] = "failure"
    g.add_run(other, JOB_NAMES, "run_number" => 99)
  end
  assert rejected?(masking), "an unrelated workflow hid a failed required run"
end

check "a push or workflow_dispatch run of the required workflow does not count" do
  %w[push workflow_dispatch].each do |event|
    only = FakeGithub.new.tap { |g| g.runs[0]["event"] = event }
    assert rejected?(only), "accepted a #{event} run alone"
    masking = FakeGithub.new.tap do |g|
      g.runs[0]["conclusion"] = "failure"
      g.add_run(WORKFLOW_PATH, JOB_NAMES, "event" => event, "run_number" => 99)
    end
    assert rejected?(masking), "a #{event} run hid a failed pull_request run"
  end
end

check "a run for another head or pull request does not count, but an unlisted pull request is allowed" do
  [{ "head_sha" => OTHER }, { "pull_requests" => [{ "number" => 8 }] }].each do |change|
    assert rejected?(FakeGithub.new.tap { |g| g.runs[0].merge!(change) }), "accepted #{change}"
  end
  assert verify_merge(api: FakeGithub.new.tap { |g| g.runs[0]["pull_requests"] = [] })
end

check "the newest matching run decides, by run number, then attempt, then id" do
  [{ "run_number" => 2, "id" => 2 }, { "run_attempt" => 2, "id" => 2 }, { "id" => 999 }].each do |newer|
    failed = FakeGithub.new.tap { |g| g.add_run(WORKFLOW_PATH, JOB_NAMES, newer.merge("conclusion" => "failure")) }
    assert rejected?(failed), "ignored a newer failed run #{newer}"
    fixed = FakeGithub.new.tap do |g|
      g.runs[0]["conclusion"] = "failure"
      g.add_run(WORKFLOW_PATH, JOB_NAMES, newer)
    end
    assert verify_merge(api: fixed), "ignored a newer successful run #{newer}"
  end
end

check "runs and jobs are read from every page" do
  github = FakeGithub.new.tap do |g|
    required = g.runs.shift
    100.times { g.add_run(".github/workflows/unrelated.yaml", []) }
    g.runs << required
    g.jobs[required["id"]] = Array.new(100) { { "name" => "Other" } } + g.jobs[required["id"]]
  end
  assert verify_merge(api: github)
end

check "the verifier script fails closed without writing outputs" do
  Dir.mktmpdir do |directory|
    event = File.join(directory, "event.json")
    output = File.join(directory, "output")
    File.write(event, "{}")
    env = { "GITHUB_EVENT_NAME" => "pull_request", "GITHUB_EVENT_PATH" => event, "GITHUB_OUTPUT" => output,
            "GITHUB_TOKEN" => "token" }
    script = File.join(ROOT, "scripts/verify_testflight_merge.rb")
    assert system(env, RbConfig.ruby, script, out: File::NULL, err: File::NULL) == false
    assert !File.exist?(output)
  end
end

check "the shared runtime loader rejects symlinks, special files and unlisted files" do
  load_runtime = lambda do |prepare|
    Dir.mktmpdir do |directory|
      app, root = %w[app actions].map { |name| File.join(File.realpath(directory), name) }
      FileUtils.mkdir_p([File.join(app, ".github"), File.join(root, "runtime")])
      File.write(File.join(root, "runtime/bootstrap.rb"), "# runtime\n")
      lock = { "revision" => MERGE, "runtime_files" => { "runtime/bootstrap.rb" => Digest::SHA256.hexdigest("# runtime\n") } }
      File.write(File.join(app, ".github/shared-actions.lock.json"), JSON.generate(lock))
      prepare.call(root)
      with_environment("QTMLEAP_ACTIONS_ROOT" => root, "QTMLEAP_ACTIONS_REVISION" => nil) do
        error_of(RuntimeError) { SharedActionsLoader.load!(app_root: app) }
      end
    end
  end
  assert load_runtime.call(->(_) {}).nil?
  { "unlisted file" => ->(root) { File.write(File.join(root, "runtime/.extra.rb"), "") },
    "directory symlink" => ->(root) { File.symlink(root, File.join(root, "runtime/linked")) },
    "dangling symlink" => ->(root) { File.symlink("/nonexistent", File.join(root, "runtime/dangling")) },
    "fifo" => ->(root) { File.mkfifo(File.join(root, "runtime/pipe")) } }.each do |name, prepare|
    assert load_runtime.call(prepare), "accepted #{name}"
  end
end

check "the deploy job reads exactly the configured Environment secrets" do
  expected = %w[TESTFLIGHT_ASC_ISSUER_ID TESTFLIGHT_ASC_KEY_CONTENT TESTFLIGHT_ASC_KEY_ID
                TESTFLIGHT_MATCH_APP_CLIENT_ID TESTFLIGHT_MATCH_APP_PRIVATE_KEY TESTFLIGHT_MATCH_PASSWORD]
  assert deploy_job.to_s.scan(/secrets\.(\w+)/).flatten.uniq.sort == expected
end

check "tokens are read-only, limited to one repository and checkouts keep no credentials" do
  steps = deploy_job.fetch("steps")
  tokens = steps.select { |step| step["uses"]&.start_with?("actions/create-github-app-token@") }
  assert tokens.to_h { |step| [step["id"], step.dig("with", "repositories")] } ==
         { "match-token" => "match", "quantumleap-token" => "QuantumLeap" }
  assert tokens.all? { |step| step.dig("with", "owner") == "qtmleap" && step.dig("with", "permission-contents") == "read" }
  assert tokens.all? { |step| step["uses"].match?(/@\h{40}\z/) }, "the action that receives the private key must be SHA-pinned"
  checkouts = steps.select { |step| step["uses"]&.start_with?("actions/checkout@") }
  assert checkouts.length == 2 && checkouts.all? { |step| step.dig("with", "persist-credentials") == false }
end

check "cleanup always runs, removes the netrc and receives no secrets" do
  cleanup = deploy_job.fetch("steps").last
  assert cleanup.fetch("if") == "always()"
  assert cleanup.fetch("run").include?('rm -f "$HOME/.netrc"')
  assert !cleanup.to_s.match?(/secrets\.|\.outputs\.token/)
end

check "all configured required checks are actual pull request jobs" do
  ReleaseConfig::REQUIRED.each do |path, checks|
    definition = workflow(File.basename(path))
    triggers = definition.fetch("on") { definition.fetch(true) }
    assert triggers.key?("pull_request"), path
    jobs = definition.fetch("jobs").values.map { |job| job.fetch("name") }
    assert (checks - jobs).empty?, "missing checks in #{path}"
  end
end

check "release and verification use the same pinned Mudmouth revision" do
  revision = ReleaseConfig::SIBLINGS.fetch("Mudmouth")
  assert workflow("integration.yaml").fetch("env").fetch("MUDMOUTH_REV") == revision, "integration dependency differs from release configuration"
  siblings = deploy_job.fetch("steps").select { |step| step.dig("with", "repository") == "qtmleap/Mudmouth" }
  assert siblings.length == 1, "expected one Mudmouth checkout"
  assert siblings.first.dig("with", "ref") == revision, "TestFlight dependency differs from release configuration"
end

check "the adapter used by integration retains credential-free cleanup" do
  source = File.read(File.join(ROOT, "fastlane/adapter.rb"))
  assert source.index('when "cleanup"') < source.index('when "authorize"')
  assert source.include?("SharedCI::Environment.child")
end
finish
