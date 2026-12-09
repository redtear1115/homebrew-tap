# frozen_string_literal: true

# Invariants of the publish workflow (issue #43) that a later edit must not quietly undo, plus
# the deploy-key helper and the pinned host key. publish.yml can't be run from a pull request,
# so these, the script tests and YAML parsing are what check it.
require "minitest/autorun"
require "fileutils"
require "open3"
require "tmpdir"
require "yaml"

class PublishWorkflowTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  WORKFLOWS = File.join(ROOT, ".github/workflows")
  GIT_HELPER = File.join(ROOT, ".github/scripts/publish-git.sh")
  KNOWN_HOSTS = File.join(ROOT, ".github/scripts/github-known-hosts")
  GITHUB_ED25519 = "SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU"
  SHELL = "bash -euo pipefail {0}"
  KEY = "PUBLISH_DEPLOY_KEY"
  ON_MAIN = "github.ref == 'refs/heads/main'"
  # The xtrace rule covers the workflows issue #43 owns; the others keep their own defaults.
  NO_XTRACE = %w[publish.yml formula-guard.yml publish-tests.yml].freeze
  PR_PULL_PERMISSIONS = {
    "actions" => "read", "attestations" => "write", "checks" => "read", "contents" => "write",
    "id-token" => "write", "issues" => "read", "pull-requests" => "write"
  }.freeze

  def workflows
    @workflows ||= Dir[File.join(WORKFLOWS, "*.yml")].sort.to_h do |path|
      [File.basename(path), YAML.safe_load_file(path)]
    end
  end

  def publish
    workflows.fetch("publish.yml")
  end

  def job(name)
    publish.fetch("jobs").fetch(name)
  end

  # Yields [path, string] for every key and string value in a parsed workflow. A key's path ends
  # in :key so it can't be mistaken for the value at that path.
  def each_string(node, path = [], &block)
    case node
    when Hash
      node.each do |key, value|
        yield(path + [key, :key], key.to_s)
        each_string(value, path + [key], &block)
      end
    when Array
      node.each_with_index { |value, i| each_string(value, path + [i], &block) }
    when String
      yield(path, node)
    end
  end

  def strings(node)
    found = []
    each_string(node) { |_, s| found << s }
    found
  end

  def uses(job)
    job.fetch("steps").map { |step| step["uses"] }.compact
  end

  def test_workflows_parse
    assert_operator workflows.size, :>=, 7
    NO_XTRACE.each { |name| assert_kind_of Hash, workflows.fetch(name), name }
  end

  def test_only_preflight_and_push_use_the_publish_environment
    found = []
    workflows.each do |file, workflow|
      (workflow["jobs"] || {}).each do |name, body|
        env = body["environment"]
        env = env["name"] if env.is_a?(Hash)
        found << [file, name] if env.to_s.include?("publish")
      end
    end
    assert_equal [["publish.yml", "preflight"], ["publish.yml", "push"]], found.sort
    assert_equal "publish", job("preflight")["environment"]
    assert_equal "publish", job("push")["environment"]
  end

  def test_deploy_key_only_in_step_env_of_the_key_loading_steps
    found = []
    workflows.each do |file, workflow|
      each_string(workflow) { |path, s| found << [file, path] if s.include?(KEY) }
      raw = File.read(File.join(WORKFLOWS, file))
      refute_includes raw, KEY, file unless file == "publish.yml"
    end
    found.each { |file, path| assert_equal "publish.yml", file, path.inspect }
    paths = found.map { |_, path| path.last == :key ? path[0...-1] : path }.uniq
    assert_equal 2, paths.length, paths.inspect
    paths.each do |path|
      assert_equal 6, path.length, path.inspect
      jobs, job_name, steps, index, env, name = path
      assert_equal ["jobs", "steps", "env", KEY], [jobs, steps, env, name], path.inspect
      assert_includes %w[preflight push], job_name
      step = job(job_name).fetch("steps").fetch(index)
      assert_equal({ KEY => "${{ secrets.#{KEY} }}" }, step["env"])
      assert_equal ".github/scripts/publish-git.sh write-key", step["run"]
    end
    assert_equal %w[preflight push], paths.map { |p| p[1] }.sort
  end

  def test_push_loads_the_key_only_after_download_and_verification
    steps = job("push").fetch("steps")
    key = steps.index { |s| s.dig("env", KEY) }
    download = steps.index { |s| s["uses"].to_s.start_with?("actions/download-artifact@") }
    verify = steps.index { |s| s["id"] == "verify" }
    push = steps.index { |s| s["run"].to_s.include?("publish-git.sh push-main") }
    remove = steps.index { |s| s["run"].to_s.include?("publish-git.sh remove-key") }
    assert_operator download, :<, verify
    assert_operator verify, :<, key
    assert_operator key, :<, push
    assert_operator push, :<, remove
    assert_equal "always()", steps[remove]["if"]
    assert_includes steps[verify]["run"], "verify-publish-bundle.rb"
  end

  def test_preflight_cleans_up_with_always
    steps = job("preflight").fetch("steps")
    create = steps.index { |s| s["id"] == "create" }
    delete = steps.index { |s| s["run"].to_s.include?("preflight-delete") }
    remove = steps.index { |s| s["run"].to_s.include?("remove-key") }
    key = steps.index { |s| s.dig("env", KEY) }
    inputs = steps.index { |s| s["name"] == "Check the inputs" }
    assert_equal [inputs, key, create, delete, remove], [inputs, key, create, delete, remove].sort
    assert_equal "always()", steps[delete]["if"]
    assert_equal "always()", steps[remove]["if"]
    assert_equal({ "CREATED" => "${{ steps.create.outcome }}" }, steps[delete]["env"])
    assert_includes steps[inputs]["run"], "^[1-9][0-9]{0,6}$"
    assert_includes steps[inputs]["run"], "^[0-9a-f]{40}$"
  end

  def test_preflight_and_push_are_guarded
    %w[preflight push].each do |name|
      body = job(name)
      assert_equal ON_MAIN, body["if"], name
      assert_equal({ "contents" => "read" }, body["permissions"], name)
      assert_equal SHELL, body.dig("defaults", "run", "shell"), name
      refute body.key?("outputs"), name
      refute body.key?("env"), name
      refute body.key?("container"), name
      assert_equal "ubuntu-latest", body["runs-on"], name
    end
    assert_equal "preflight", job("pr-pull")["needs"]
    assert_equal "pr-pull", job("push")["needs"]
  end

  def test_pr_pull_has_no_key_environment_outputs_or_push
    body = job("pr-pull")
    refute body.key?("environment")
    refute body.key?("outputs")
    assert_equal PR_PULL_PERMISSIONS, body["permissions"]
    assert_equal SHELL, body.dig("defaults", "run", "shell")
    text = strings(body)
    refute(text.any? { |s| s.include?(KEY) })
    refute(text.any? { |s| s.include?("git-try-push") })
    refute(text.any? { |s| s.match?(/\bgit\b.*\bpush\b/) })
    bundle = body.fetch("steps").find { |s| s["run"].to_s.include?("bundle create") }
    lines = bundle["run"].lines
    stop = lines.index { |l| l.include?('echo "::stop-commands::$token"') }
    log_line = lines.index { |l| l.include?(" log ") }
    resume = lines.index { |l| l.include?('echo "::$token::"') }
    assert_equal 3, [stop, log_line, resume].compact.length
    assert_operator stop, :<, log_line
    assert_operator log_line, :<, resume
    upload = body.fetch("steps").find { |s| s["uses"].to_s.start_with?("actions/upload-artifact@") }
    assert_equal "publish-bundle", upload.dig("with", "name")
    assert_equal "${{ runner.temp }}/publish-bundle/publish.bundle", upload.dig("with", "path")
  end

  def test_push_reads_no_outputs_and_runs_no_homebrew_or_cache
    body = job("push")
    text = strings(body)
    refute(text.any? { |s| s.match?(/needs\.[\w-]+\.outputs/) })
    refute(text.any? { |s| s.match?(/\bbrew\b/) })
    %w[preflight push].each do |name|
      actions = uses(job(name)).map { |u| u.split("@").first }
      allowed = name == "push" ? %w[actions/checkout actions/download-artifact] : %w[actions/checkout]
      assert_equal allowed, actions.uniq, name
    end
    checkout = body.fetch("steps").find { |s| s["uses"].to_s.start_with?("actions/checkout@") }
    assert_equal({ "persist-credentials" => false, "fetch-depth" => 0 }, checkout["with"])
    download = body.fetch("steps").find { |s| s["uses"].to_s.start_with?("actions/download-artifact@") }
    assert_equal({ "name" => "publish-bundle", "path" => "${{ runner.temp }}/publish-bundle" }, download["with"])
  end

  def test_publish_inputs_permissions_and_concurrency
    inputs = publish.fetch(true).fetch("workflow_dispatch").fetch("inputs")
    assert_equal true, inputs.dig("pull_request", "required")
    assert_equal true, inputs.dig("head_sha", "required")
    assert_equal [true], publish.keys.select { |k| k == true }
    assert_equal({ "workflow_dispatch" => publish[true]["workflow_dispatch"] }, publish[true])
    assert_equal({}, publish["permissions"])
    assert_equal({ "group" => "publish", "cancel-in-progress" => false }, publish["concurrency"])
    refute publish.key?("defaults")
    assert_equal %w[preflight pr-pull push], publish["jobs"].keys
  end

  def test_every_action_is_pinned_to_a_full_sha
    workflows.each do |file, workflow|
      each_string(workflow) do |path, s|
        next unless path.last == "uses"

        assert_match(/\A[^@\s]+@[0-9a-f]{40}\z/, s, "#{file} #{path.inspect}")
      end
    end
  end

  def test_no_xtrace_in_issue_43_workflows
    NO_XTRACE.each do |file|
      each_string(workflows.fetch(file)) do |path, s|
        if path.last == "shell"
          refute_match(/(?:\A|\s)-[a-zA-Z]*x/, s, "#{file} #{path.inspect}")
          assert_equal SHELL, s, "#{file} #{path.inspect}"
        end
        refute_match(/\bset\s+(?:-[a-zA-Z]*x|-o\s+xtrace)|\bbash\s+-[a-zA-Z]*x/, s, "#{file} #{path.inspect}") if path.last == "run"
      end
    end
    %w[publish-git.sh formula-guard.sh].each do |script|
      refute_match(/\bset\s+(?:-[a-zA-Z]*x|-o\s+xtrace)/, File.read(File.join(ROOT, ".github/scripts", script)), script)
    end
  end

  def test_formula_guard_always_reports
    workflow = workflows.fetch("formula-guard.yml")
    assert_equal({ "pull_request" => nil }, workflow[true])
    assert_equal ["formula-via-pr-pull"], workflow["jobs"].keys
    body = workflow["jobs"]["formula-via-pr-pull"]
    assert_equal "formula-via-pr-pull", body["name"]
    refute body.key?("if")
    refute body.key?("needs")
    assert_equal({ "contents" => "read" }, body["permissions"])
    assert_equal SHELL, body.dig("defaults", "run", "shell")
    steps = body.fetch("steps")
    refute(steps.any? { |s| s.key?("if") || s.key?("continue-on-error") })
    assert_equal({ "ref" => "${{ github.event.pull_request.head.sha }}", "fetch-depth" => 0,
                   "persist-credentials" => false }, steps.first["with"])
    assert_equal ".github/scripts/formula-guard.sh", steps.last["run"]
  end

  def test_pinned_github_host_key
    lines = File.read(KNOWN_HOSTS).lines
    assert_equal 1, lines.length
    assert_match(/\Agithub\.com ssh-ed25519 AAAA[0-9A-Za-z+\/]+={0,2}\n\z/, lines.first)
    out, status = Open3.capture2e("ssh-keygen", "-lf", KNOWN_HOSTS)
    assert status.success?, out
    assert_equal "256 #{GITHUB_ED25519} github.com (ED25519)", out.strip
  end

  def helper(*args, env: {})
    Open3.capture3(env, GIT_HELPER, *args)
  end

  def test_ssh_command_has_every_hardening_option
    Dir.mktmpdir do |tmp|
      out, err, status = helper("ssh-command", env: { "RUNNER_TEMP" => tmp })
      assert status.success?, err
      expected = "/usr/bin/ssh -F /dev/null -i #{tmp}/publish-deploy-key -o IdentitiesOnly=yes " \
                 "-o IdentityAgent=none -o BatchMode=yes -o StrictHostKeyChecking=yes " \
                 "-o UserKnownHostsFile=#{KNOWN_HOSTS} -o GlobalKnownHostsFile=/dev/null " \
                 "-o HostKeyAlgorithms=ssh-ed25519 -o UpdateHostKeys=no"
      assert_equal expected, out.strip
    end
  end

  def test_key_file_is_0600_and_removed
    Dir.mktmpdir do |tmp|
      secret = "-----BEGIN OPENSSH PRIVATE KEY-----\r\nnot-a-real-key\r\n-----END OPENSSH PRIVATE KEY-----\n\n"
      out, err, status = helper("write-key", env: { "RUNNER_TEMP" => tmp, KEY => secret })
      assert status.success?, err
      refute_includes out + err, "not-a-real-key"
      path = File.join(tmp, "publish-deploy-key")
      assert_equal 0o600, File.stat(path).mode & 0o777
      assert_equal "-----BEGIN OPENSSH PRIVATE KEY-----\nnot-a-real-key\n-----END OPENSSH PRIVATE KEY-----\n",
                   File.read(path)
      _, err, status = helper("write-key", env: { "RUNNER_TEMP" => tmp, KEY => secret })
      refute status.success?
      assert_includes err, "already exists"
      _, err, status = helper("remove-key", env: { "RUNNER_TEMP" => tmp })
      assert status.success?, err
      refute File.exist?(path)
    end
  end

  def test_missing_secret_points_to_the_setup_steps
    Dir.mktmpdir do |tmp|
      _, err, status = helper("write-key", env: { "RUNNER_TEMP" => tmp, KEY => "" })
      refute status.success?
      assert_includes err, "::error::PUBLISH_DEPLOY_KEY is empty"
      assert_includes err, "RELEASING.md"
      refute File.exist?(File.join(tmp, "publish-deploy-key"))
    end
  end

  def test_porcelain_checks
    sha = "a" * 40
    cases = [
      [" ", "refs/heads/main", "..", " \t#{sha}:refs/heads/main\t1111111..2222222\nDone\n", true],
      [" ", "refs/heads/main", "..", "+\t#{sha}:refs/heads/main\t1111111...2222222 (forced update)\n", false],
      [" ", "refs/heads/main", "..", "!\t#{sha}:refs/heads/main\t[rejected] (non-fast-forward)\n", false],
      [" ", "refs/heads/main", "..", "=\t#{sha}:refs/heads/main\t[up to date]\n", false],
      [" ", "refs/heads/main", "..", " \t#{sha}:refs/heads/main-x\t1111111..2222222\n", false],
      [" ", "refs/heads/main", "..", " \t#{sha}:refs/heads/x/refs/heads/main\t1111111..2222222\n", false],
      [" ", "refs/heads/main", "..", "  \t#{sha}:refs/heads/main\t1111111..2222222\n", false],
      [" ", "refs/heads/main", "..", "", false],
      ["*", "refs/heads/publish-preflight/1-1", "[new branch]",
       "*\t#{sha}:refs/heads/publish-preflight/1-1\t[new branch] extra\n", false],
      ["*", "refs/heads/publish-preflight/1-1", "[new branch]",
       "*\t#{sha}:refs/heads/publish-preflight/1-1\t[new branch]\n", true],
      ["*", "refs/heads/publish-preflight/1-1", "[new branch]",
       "!\t#{sha}:refs/heads/publish-preflight/1-1\t[remote rejected] (permission denied)\n", false],
      ["-", "refs/heads/publish-preflight/1-1", "[deleted]", "-\t:refs/heads/publish-preflight/1-1\t[deleted]\n", true],
    ]
    cases.each do |flag, ref, status_text, input, ok|
      _, _, status = Open3.capture3(GIT_HELPER, "check-porcelain", flag, ref, status_text, stdin_data: input)
      assert_equal ok, status.success?, input.inspect
    end
  end

  def test_push_main_rejects_a_malformed_sha_before_using_the_key
    Dir.mktmpdir do |tmp|
      _, err, status = helper("push-main", "main", env: { "RUNNER_TEMP" => tmp, "GITHUB_REPOSITORY" => "a/b" })
      refute status.success?
      assert_includes err, "usage: push-main"
    end
  end
end
