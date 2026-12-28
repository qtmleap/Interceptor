#!/usr/bin/env ruby
# frozen_string_literal: true

# Secret-free gate before TestFlight (the `Verify merge` job in deployment.yaml). It proves that the
# push is one new merge of a same-repository pull request whose required workflow runs passed, and that
# it is still the tip of its branch. It needs only Ruby and a read-only GITHUB_TOKEN.
require "json"
require "net/http"
require "uri"
require_relative "../fastlane/lib/release_config"

class TestflightMergeVerifier
  class Error < StandardError; end

  BRANCHES = %w[develop master].freeze
  SHA = /\A[0-9a-f]{40}\z/
  # GitHub can record the merge on the pull request shortly after the push event.
  LOOKUP_ATTEMPTS = 3
  PAGE_SIZE = 100
  MAX_PAGES = 10

  class GithubApi
    ATTEMPTS = 3

    def initialize(token:, base: "https://api.github.com")
      raise Error, "GITHUB_TOKEN is empty" if token.to_s.empty?

      @token = token
      @base = base
    end

    # A push may upload only on its first attempt, so ride out transient API failures here.
    def get(path)
      uri = URI("#{@base}#{path}")
      failure = nil
      ATTEMPTS.times do |attempt|
        sleep(attempt * 5) if attempt.positive?
        begin
          response = request(uri)
          return JSON.parse(response.body) if response.is_a?(Net::HTTPSuccess)

          failure = "HTTP #{response.code}"
          break unless response.is_a?(Net::HTTPServerError) || response.is_a?(Net::HTTPTooManyRequests)
        rescue IOError, SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError => e
          failure = e.class.name
        end
      end
      raise Error, "GitHub API request failed (#{failure}): #{uri.path}"
    end

    private

    def request(uri)
      headers = {
        "Accept" => "application/vnd.github+json",
        "Authorization" => "Bearer #{@token}",
        "X-GitHub-Api-Version" => "2022-11-28",
        "User-Agent" => "testflight-merge-verifier"
      }
      Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 30) do |http|
        http.get(uri.request_uri, headers)
      end
    end
  end

  def initialize(env:, event:, api:, pause: ->(seconds) { sleep(seconds) })
    @env = env
    @event = event
    @api = api
    @pause = pause
  end

  def call
    branch = verify_event!
    sha = @env.fetch("GITHUB_SHA")
    head = verify_merge_commit!(sha)
    number = Integer(merged_pull_request!(sha, branch, head).fetch("number"))
    verify_checks!(head, number)
    verify_live_tip!(sha, branch)
    { "sha" => sha, "pr_number" => number }
  end

  private

  def reject_unless(condition, message)
    raise Error, message unless condition
  end

  def repository = ReleaseConfig::REPOSITORY

  def verify_event!
    reject_unless(@env["GITHUB_EVENT_NAME"] == "push", "only a push may deploy")
    reject_unless(@env["GITHUB_RUN_ATTEMPT"] == "1", "only the first attempt of a run may deploy")
    reject_unless(@env["GITHUB_REPOSITORY"] == repository, "unexpected repository")
    branch = BRANCHES.find { |name| @env["GITHUB_REF"] == "refs/heads/#{name}" }
    reject_unless(branch, "only develop and master may deploy")
    reject_unless(@event["ref"] == @env["GITHUB_REF"], "event ref differs from GITHUB_REF")
    %w[forced created deleted].each do |flag|
      reject_unless(@event[flag] == false, "the push must not be #{flag}")
    end
    reject_unless(@env["GITHUB_SHA"].to_s.match?(SHA), "invalid GITHUB_SHA")
    reject_unless(@event["after"] == @env["GITHUB_SHA"], "event head differs from GITHUB_SHA")
    reject_unless(@event["before"].to_s.match?(SHA), "invalid previous tip")
    branch
  end

  # Returns the second parent: the head that was merged.
  def verify_merge_commit!(sha)
    commit = @api.get("/repos/#{repository}/git/commits/#{sha}")
    parents = commit.fetch("parents").map { |parent| parent.fetch("sha") }
    reject_unless(parents.length == 2, "the pushed commit is not a two-parent merge commit")
    reject_unless(parents.first == @event["before"], "the push adds more than one merge to the previous tip")
    parents.last
  end

  # `commits/<sha>/pulls` omits merged pull requests for commits outside the default branch, so the
  # recently closed pull requests of the pushed branch are searched instead.
  def merged_pull_request!(sha, branch, head)
    path = "/repos/#{repository}/pulls?state=closed&base=#{branch}&sort=updated&direction=desc&per_page=100"
    matches = []
    LOOKUP_ATTEMPTS.times do |attempt|
      @pause.call(5) if attempt.positive?
      matches = @api.get(path).select { |pr| pr["merge_commit_sha"] == sha && pr["merged_at"] }
      break unless matches.empty?
    end
    reject_unless(matches.length == 1, "no single merged pull request produced this commit")
    pull_request = matches.first
    reject_unless(pull_request.dig("base", "ref") == branch, "the pull request targets another branch")
    [%w[base repo], %w[head repo]].each do |keys|
      reject_unless(pull_request.dig(*keys, "full_name") == repository, "the pull request is not from this repository")
    end
    reject_unless(pull_request.dig("head", "sha") == head, "the merged parent is not the pull request head")
    pull_request
  end

  # A check's name and app do not say which workflow produced it, so each required job is read from the
  # pull_request run of its own workflow file.
  def verify_checks!(head, number)
    runs = list("/repos/#{repository}/actions/runs?head_sha=#{head}", "workflow_runs")
    ReleaseConfig::REQUIRED.each do |workflow_path, job_names|
      run = latest_run(runs, workflow_path, head, number)
      reject_unless(run, "no pull_request run of the required workflow: #{workflow_path}")
      require_success!(run, "required workflow run did not succeed: #{workflow_path}")
      verify_jobs!(run.fetch("id"), workflow_path, job_names)
    end
  end

  # Require an explicit pull request association so a run for another PR sharing the same head SHA
  # cannot be accepted.
  def latest_run(runs, workflow_path, head, number)
    matches = runs.select do |run|
      pulls = run["pull_requests"].to_a
      run["path"] == workflow_path && run["event"] == "pull_request" && run["head_sha"] == head &&
        pulls.any? { |pr| pr["number"] == number }
    end
    matches.max_by { |run| [run.fetch("run_number"), run.fetch("run_attempt"), run.fetch("id")] }
  end

  def verify_jobs!(run_id, workflow_path, job_names)
    jobs = list("/repos/#{repository}/actions/runs/#{run_id}/jobs?filter=latest", "jobs")
    job_names.each do |name|
      matches = jobs.select { |job| job["name"] == name }
      reject_unless(!matches.empty?, "required check is missing from #{workflow_path}: #{name}")
      matches.each { |job| require_success!(job, "required check did not succeed: #{name}") }
    end
  end

  def require_success!(result, message)
    reject_unless(result["status"] == "completed" && result["conclusion"] == "success",
                  "#{message} (#{result['conclusion'] || result['status']})")
  end

  # Reads every page of a list; `path` already has a query string.
  def list(path, key)
    items = []
    1.upto(MAX_PAGES) do |page|
      batch = @api.get("#{path}&per_page=#{PAGE_SIZE}&page=#{page}").fetch(key)
      items.concat(batch)
      return items if batch.length < PAGE_SIZE
    end
    raise Error, "too many #{key} to verify"
  end

  # Rejects a run that waited in the queue while the branch moved on.
  def verify_live_tip!(sha, branch)
    tip = @api.get("/repos/#{repository}/git/ref/heads/#{branch}").dig("object", "sha")
    reject_unless(tip == sha, "#{branch} has moved since this push")
  end
end

if __FILE__ == $PROGRAM_NAME
  begin
    result = TestflightMergeVerifier.new(
      env: ENV.to_h,
      event: JSON.parse(File.read(ENV.fetch("GITHUB_EVENT_PATH"))),
      api: TestflightMergeVerifier::GithubApi.new(token: ENV["GITHUB_TOKEN"])
    ).call
    File.open(ENV.fetch("GITHUB_OUTPUT"), "a") do |output|
      result.each { |key, value| output.puts("#{key}=#{value}") }
    end
    puts "Verified the merge of pull request ##{result.fetch('pr_number')} at #{result.fetch('sha')}"
  rescue TestflightMergeVerifier::Error, JSON::ParserError, KeyError, SystemCallError => e
    warn "::error::Merge verification failed: #{e.message}"
    exit 1
  end
end
