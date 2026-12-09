# frozen_string_literal: true

# Tests formula-guard.sh against throwaway git repositories. origin/main is a plain ref here; in
# CI it comes from the full-history checkout.
require "minitest/autorun"
require "fileutils"
require "open3"
require "tmpdir"

class FormulaGuardTest < Minitest::Test
  SCRIPT = File.expand_path("formula-guard.sh", __dir__)
  GIT_ENV = {
    "GIT_CONFIG_GLOBAL" => "/dev/null",
    "GIT_CONFIG_NOSYSTEM" => "1",
    "GIT_AUTHOR_NAME" => "Test",
    "GIT_AUTHOR_EMAIL" => "test@example.com",
    "GIT_COMMITTER_NAME" => "Test",
    "GIT_COMMITTER_EMAIL" => "test@example.com",
  }.freeze

  def setup
    @dir = Dir.mktmpdir
    git "init", "-q", "-b", "main"
    write "Formula/marsdawn.rb", "class Marsdawn < Formula\nend\n"
    write ".github/workflows/x.yml", "name: x\n"
    commit "base"
    git "update-ref", "refs/remotes/origin/main", "HEAD"
    git "switch", "-q", "-c", "pr"
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def git(*args)
    out, status = Open3.capture2e(GIT_ENV, "git", "-C", @dir, *args)
    assert status.success?, out
    out
  end

  def write(path, content)
    full = File.join(@dir, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
  end

  def commit(message)
    git "add", "-A"
    git "commit", "-q", "--allow-empty", "-m", message
  end

  def run_guard
    out, status = Open3.capture2e(GIT_ENV, SCRIPT, chdir: @dir)
    [out, status.exitstatus]
  end

  def assert_red(*names)
    out, code = run_guard
    assert_equal 1, code, out
    assert_includes out, "::error::This pull request changes Formula/"
    token = out[/^::stop-commands::([0-9a-f]{32})$/, 1]
    refute_nil token, out
    listed = out[/^::stop-commands::#{token}\n(.*)^::#{token}::$/m, 1]
    assert_equal names.sort, listed.lines.map(&:chomp).sort, out
  end

  def assert_green
    out, code = run_guard
    assert_equal 0, code, out
    assert_includes out, "changes nothing under Formula/"
  end

  def test_change_to_a_formula_is_red
    write "Formula/marsdawn.rb", "class Marsdawn < Formula\n  # bump\nend\n"
    commit "bump"
    assert_red "Formula/marsdawn.rb"
  end

  def test_new_file_under_formula_is_red
    write "Formula/zz-guard-probe.txt", "probe\n"
    commit "probe"
    assert_red "Formula/zz-guard-probe.txt"
  end

  def test_deleting_a_formula_is_red
    git "rm", "-q", "Formula/marsdawn.rb"
    commit "delete"
    assert_red "Formula/marsdawn.rb"
  end

  def test_renaming_a_formula_out_of_formula_is_red
    git "mv", "Formula/marsdawn.rb", "marsdawn.rb"
    commit "rename"
    assert_red "Formula/marsdawn.rb"
  end

  def test_renaming_within_formula_lists_both_names
    git "mv", "Formula/marsdawn.rb", "Formula/marsdawn2.rb"
    commit "rename"
    assert_red "Formula/marsdawn.rb", "Formula/marsdawn2.rb"
  end

  def test_untouched_formula_is_green
    write "README.md", "docs\n"
    commit "docs"
    assert_green
  end

  def test_only_github_changes_is_green
    write ".github/workflows/x.yml", "name: y\n"
    write ".github/scripts/new.sh", "true\n"
    commit "ci"
    assert_green
  end

  def test_pull_request_behind_main_is_green
    # main moved on (a release changed the formula) after the pull request branched off.
    write "README.md", "docs\n"
    commit "docs"
    git "switch", "-q", "main"
    write "Formula/marsdawn.rb", "class Marsdawn < Formula\n  # released\nend\n"
    commit "release"
    git "update-ref", "refs/remotes/origin/main", "HEAD"
    git "switch", "-q", "pr"
    assert_green
  end

  def test_compares_with_origin_main_not_a_stale_base
    # The formula change is already on origin/main; the pull request only adds docs on top.
    write "Formula/marsdawn.rb", "class Marsdawn < Formula\n  # released\nend\n"
    commit "release"
    git "update-ref", "refs/remotes/origin/main", "HEAD"
    write "README.md", "docs\n"
    commit "docs"
    assert_green
  end

  def test_change_reverted_within_the_pull_request_is_green
    write "Formula/marsdawn.rb", "class Marsdawn < Formula\n  # demo\nend\n"
    commit "demo"
    write "Formula/marsdawn.rb", "class Marsdawn < Formula\nend\n"
    commit "revert demo"
    assert_green
  end

  def test_workflow_command_in_a_file_name_is_inside_stop_commands
    name = "Formula/::error::x.rb"
    write name, "x\n"
    commit "evil"
    out, code = run_guard
    assert_equal 1, code
    token = out[/^::stop-commands::([0-9a-f]{32})$/, 1]
    inside = out[/^::stop-commands::#{token}\n(.*)^::#{token}::$/m, 1]
    assert_includes inside, name
    refute_includes out.sub(inside, ""), name
  end

  def test_missing_origin_main_fails
    git "update-ref", "-d", "refs/remotes/origin/main"
    out, code = run_guard
    assert_equal 2, code, out
    assert_includes out, "origin/main is missing"
  end
end
