# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"

class CheckBottleVersionTest < Minitest::Test
  SCRIPT = File.expand_path("check-bottle-version.rb", __dir__)
  RELEASES = "https://github.com/redtear1115/homebrew-tap/releases/download"

  def formula(version, bottle: version, rebuild: nil, revision: nil)
    source = +<<~FORMULA
      class Marsdawn < Formula
        desc "Command-line Markdown to PDF renderer"
        url "https://github.com/redtear1115/mars-dawn-kit/archive/refs/tags/#{version}.tar.gz"
        sha256 "b5b55a5182c992048d07917e69e5015b4b2613ba1b2f1977e3ed75270e68d937"
    FORMULA
    source << "  revision #{revision}\n" if revision
    if bottle
      source << <<~BOTTLE.gsub(/^/, "  ")
        bottle do
          root_url "#{RELEASES}/marsdawn-#{bottle}"
          sha256 cellar: :any_skip_relocation, arm64_sequoia: "285130155fb892b4ee8080196b0fdf11c50fafa1e1fa0a6b5a37a252ab5119a6"
        end
      BOTTLE
      source.sub!(/^    sha256/, "    rebuild #{rebuild}\n    sha256") if rebuild
    end
    source << "end\n"
  end

  def assert_check(source, status, message, modes: [[], ["--require-bottle"]])
    Dir.mktmpdir do |dir|
      file = File.join(dir, "marsdawn.rb")
      File.write(file, source)
      modes.each do |flags|
        output, result = Open3.capture2e(RbConfig.ruby, SCRIPT, *flags, file)
        assert_equal status, result.exitstatus, output
        assert_includes output, "::error file=#{file}::" if status == 1
        assert_includes output, message
      end
    end
  end

  def test_incident_states
    [
      ["0.6.3", "0.6.2"], # 6c5d017
      ["0.7.7", "0.7.6"], # d98231d
      ["0.7.10", "0.7.8"] # c92dc0c
    ].each do |version, stale|
      assert_check formula(version, bottle: stale), 1,
                   "url version: #{version}. root_url found: #{RELEASES}/marsdawn-#{stale}. Expected: #{RELEASES}/marsdawn-#{version}."
    end
  end

  def test_matching_bottle
    assert_check formula("0.7.8"), 0, "bottle root_url matches"
  end

  def test_rebuild_keeps_the_same_root_url
    assert_check formula("0.7.7", rebuild: 1), 0, "bottle root_url matches"
  end

  def test_missing_bottle
    source = formula("0.7.7", bottle: nil)
    assert_check source, 0, "Publish this PR with publish.yml", modes: [[]]
    assert_check source, 1, "Bottle block is missing", modes: [["--require-bottle"]]
  end

  def test_revision_changes_the_expected_root_url
    assert_check formula("0.7.7", bottle: "0.7.7_1", revision: 1), 0, "marsdawn-0.7.7_1"
    assert_check formula("0.7.7", revision: 1), 1, "Expected: #{RELEASES}/marsdawn-0.7.7_1."
  end

  def test_version_prefix_is_not_a_match
    assert_check formula("0.7.1", bottle: "0.7.10"), 1, "does not match"
  end

  def test_wrong_repository
    assert_check formula("0.7.8").sub(RELEASES, RELEASES.sub("homebrew-tap", "other-tap")), 1, "does not match"
  end

  def test_missing_root_url
    assert_check formula("0.7.8").sub(/^.*root_url.*\n/, ""), 1, "exactly one root_url"
  end

  def test_unparseable_url
    assert_check formula("v0.7.8"), 1, "Expected exactly one top-level url"
  end

  def test_two_bottle_blocks
    source = formula("0.7.8")
    block = source[/^  bottle do\n.*?^  end\n/m]
    assert_check source.sub(/end\n\z/, "#{block}end\n"), 1, "at most one standard bottle block"
  end

  def test_stray_differently_indented_bottle_block
    source = formula("0.7.8")
    block = source[/^  bottle do\n.*?^  end\n/m].gsub(/^/, "  ")
    assert_check source.sub(/end\n\z/, "#{block}end\n"), 1, "standard bottle do block"
  end

  def test_ignores_commented_out_root_url
    source = formula("0.7.8").sub(/^    root_url/, "    # root_url \"stale\"\n    root_url")
    assert_check source, 0, "root_url found: #{RELEASES}/marsdawn-0.7.8."
  end

  def test_rejects_unsupported_declarations
    source = formula("0.7.8")
    url = source[/^  url .*\n/]
    assert_check source.sub(url, ""), 1, "exactly one top-level url"
    assert_check source.sub(url, url * 2), 1, "exactly one top-level url"
    assert_check source.sub(url, url + "  version '0.7.8'\n"), 1, "Explicit top-level version"
    assert_check source.sub(/^    sha256.*\n/, ""), 1, "missing a sha256 line"
    assert_check source.sub(/^  end\n/, ""), 1, "unterminated block"
    root = source[/^    root_url .*\n/]
    assert_check source.sub(root, root * 2), 1, "exactly one root_url"
    assert_check source.sub(url, url + root), 1, "exactly one root_url"
    assert_check source.sub("bottle do", "bottle {").sub(/^  end$/, "  }"), 1, "standard bottle do block"
  end
end
