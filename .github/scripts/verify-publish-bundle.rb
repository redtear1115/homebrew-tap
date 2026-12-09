#!/usr/bin/env ruby
# frozen_string_literal: true

# Verifies the git bundle that publish.yml's `pr-pull` job hands to its `push` job (issue #43),
# before `push` loads the deploy key. `pr-pull` runs formula Ruby, so the bundle and everything
# about it is untrusted. This trusts three things only: the dispatch inputs (passed as
# arguments), the bundle's own content, and the live repository (fetched here).
#
#   verify-publish-bundle.rb --bundle-dir DIR --pull-request N --head-sha SHA \
#                            --repository OWNER/REPO --remote URL
#
# Run inside a checkout of main. On success prints the commits and writes `tip=<sha>` to
# $GITHUB_OUTPUT. Text that comes from the bundle or the pull request is printed only between
# ::stop-commands:: markers, where GitHub doesn't run workflow commands.
require "open3"
require "optparse"
require "securerandom"

module VerifyPublishBundle
  BUNDLE_NAME = "publish.bundle"
  MAX_BUNDLE_BYTES = 1024 * 1024
  MAX_COMMITS = 10
  SHA = /\A[0-9a-f]{40}\z/.freeze
  PULL_REQUEST = /\A[1-9][0-9]{0,6}\z/.freeze
  REPOSITORY = %r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z}.freeze
  FORMULA_PATH = %r{\AFormula/[a-z0-9][a-z0-9+_.-]*\.rb\z}.freeze
  RAW_CHANGE = /\A:100644 100644 [0-9a-f]{40} [0-9a-f]{40} M\z/.freeze
  LIVE_MAIN = "refs/publish/live-main"
  PR_HEAD = "refs/publish/pr-head"
  BUNDLE_TIP = "refs/publish/bundle-tip"
  GIT_CONFIG = %w[
    -c core.hooksPath=/dev/null -c fetch.fsckObjects=true -c transfer.fsckObjects=true
    -c fetch.recurseSubmodules=false -c submodule.recurse=false
  ].freeze
  REDISPATCH = "main moved since pr-pull ran. Dispatch publish.yml again; this workflow never rebases."

  class Failure < StandardError
    attr_reader :untrusted

    def initialize(message, untrusted = [])
      super(message)
      @untrusted = untrusted
    end
  end

  module_function

  def fail!(message, untrusted = [])
    raise Failure.new(message, Array(untrusted))
  end

  def print_untrusted(title, lines)
    token = SecureRandom.hex(16)
    puts title
    puts "::stop-commands::#{token}"
    lines.each { |line| puts line.to_s.dup.force_encoding(Encoding::BINARY).gsub(/[^\t\x20-\x7e]/n, "?") }
    puts "::#{token}::"
  end

  def git(*args, allow_failure: false)
    out, err, status = Open3.capture3({ "GIT_TERMINAL_PROMPT" => "0" }, "git", *GIT_CONFIG, *args, binmode: true)
    return [out, status.success?] if allow_failure

    fail!("git #{args.first} failed.", err.lines) unless status.success?
    out
  end

  def rev(ref)
    git("rev-parse", "--verify", "--quiet", "#{ref}^{commit}").strip
  end

  def blob(commit, path)
    git("cat-file", "blob", "#{commit}:#{path}")
  end

  def blob_or_nil(commit, path)
    out, ok = git("cat-file", "blob", "#{commit}:#{path}", allow_failure: true)
    ok ? out : nil
  end

  def parse_args(argv)
    opts = {}
    OptionParser.new do |parser|
      %w[bundle-dir pull-request head-sha repository remote].each do |name|
        parser.on("--#{name} VALUE") { |value| opts[name.tr("-", "_").to_sym] = value }
      end
    end.parse!(argv)
    fail!("Unexpected arguments.") unless argv.empty?
    %i[bundle_dir pull_request head_sha repository remote].each do |key|
      fail!("--#{key.to_s.tr('_', '-')} is required.") if opts[key].to_s.empty?
    end
    fail!("pull_request must match ^[1-9][0-9]{0,6}$.") unless opts[:pull_request].match?(PULL_REQUEST)
    fail!("head_sha must be a full 40-character lowercase SHA.") unless opts[:head_sha].match?(SHA)
    fail!("The repository name is malformed.") unless opts[:repository].match?(REPOSITORY)
    opts
  rescue OptionParser::ParseError
    fail!("Could not parse the arguments.")
  end

  # The artifact directory must hold exactly the one bundle file, as a regular file.
  def bundle_path(dir)
    fail!("The artifact directory is missing or a symlink.") unless File.lstat(dir).directory?
    entries = Dir.children(dir)
    fail!("The artifact must contain exactly #{BUNDLE_NAME}.", entries) unless entries == [BUNDLE_NAME]
    path = File.join(dir, BUNDLE_NAME)
    stat = File.lstat(path)
    fail!("#{BUNDLE_NAME} is not a regular file.") unless stat.file? && !stat.symlink?
    fail!("#{BUNDLE_NAME} is #{stat.size} bytes; the limit is #{MAX_BUNDLE_BYTES}.") if stat.size > MAX_BUNDLE_BYTES
    File.expand_path(path)
  rescue SystemCallError
    fail!("Could not read the artifact directory.")
  end

  # Parses the v2 bundle header: one prerequisite, one head, refs/heads/main.
  def bundle_header(path)
    data = File.binread(path, 64 * 1024)
    header_end = data.index("\n\n")
    fail!("The bundle has no header terminator.") unless header_end
    lines = data[0...header_end].split("\n", -1)
    fail!("The bundle is not a v2 git bundle.") unless lines.shift == "# v2 git bundle"
    prerequisites = []
    heads = []
    lines.each do |line|
      if (m = line.match(/\A-([0-9a-f]{40})(?: [^\n]*)?\z/n))
        fail!("Bundle prerequisites must come before its heads.") unless heads.empty?
        prerequisites << m[1]
      elsif (m = line.match(%r{\A([0-9a-f]{40}) (refs/[!-~]+)\z}n))
        heads << [m[1], m[2]]
      else
        fail!("The bundle header has an unexpected line.", [line])
      end
    end
    fail!("The bundle must have exactly one prerequisite.", prerequisites) unless prerequisites.one?
    fail!("The bundle must have exactly one head.", heads.map { |h| h.join(" ") }) unless heads.one?
    fail!("The bundle head must be refs/heads/main.", [heads.first[1]]) unless heads.first[1] == "refs/heads/main"
    { prerequisite: prerequisites.first, tip: heads.first[0] }
  end

  def fetch_live(remote, pull_request)
    git("fetch", "--no-tags", "--no-write-fetch-head", "--", remote,
        "+refs/heads/main:#{LIVE_MAIN}", "+refs/pull/#{pull_request}/head:#{PR_HEAD}")
    [rev(LIVE_MAIN), rev(PR_HEAD)]
  end

  def fetch_bundle(path, expected_tip)
    git("update-ref", "-d", BUNDLE_TIP)
    git("bundle", "verify", "--quiet", path)
    git("fetch", "--no-tags", "--no-write-fetch-head", "--", path, "refs/heads/main:#{BUNDLE_TIP}")
    tip = rev(BUNDLE_TIP)
    fail!("The fetched bundle tip differs from its header.") unless tip == expected_tip
    tip
  end

  # Newest first. Every commit has exactly one parent and the oldest sits on live main.
  def linear_commits(base, tip)
    _, ancestor = git("merge-base", "--is-ancestor", base, tip, allow_failure: true)
    fail!("The bundle does not build on main.") unless ancestor
    lines = git("rev-list", "--parents", "#{base}..#{tip}").split("\n")
    commits = lines.map do |line|
      ids = line.split(" ")
      fail!("The bundle contains a merge or root commit.", [line]) unless ids.length == 2
      ids
    end
    fail!("The bundle adds no commits.") if commits.empty?
    commits.each_cons(2) { |(_, parent), (older, _)| fail!("The bundle history is not a chain.") unless parent == older }
    fail!("The bundle history does not start at main.") unless commits.last[1] == base
    commits.map(&:first)
  end

  # Files a commit changes; only modified Formula/*.rb regular files, never renames or mode changes.
  def changed_files(commit)
    fields = git("diff-tree", "-r", "--no-renames", "--no-commit-id", "--raw", "--no-abbrev", "-z", commit).split("\0")
    fail!("A bundle commit changes nothing.", [commit]) if fields.empty?
    fail!("Unexpected diff-tree output.", [commit]) if fields.length.odd?
    fields.each_slice(2).map do |meta, path|
      unless meta.match?(RAW_CHANGE) && path.match?(FORMULA_PATH)
        fail!("A bundle commit makes a change other than modifying a Formula/*.rb file in place.",
              ["#{commit} #{meta} #{path}"])
      end
      path
    end
  end

  def name_set(*range)
    git("diff", "--name-only", "--no-renames", "-z", *range).split("\0").sort
  end

  def formula_version(lines, path)
    urls = lines.grep(/\A  url\b/n)
    version = urls.first[%r{\A  url "https://github\.com/[!-~&&[^"]]+/archive/refs/tags/(\d+\.\d+\.\d+)\.tar\.gz"\z}n, 1] if urls.one?
    fail!("Cannot read the version from the url line.", [path]) unless version
    revisions = lines.grep(/\A  revision\b/n)
    fail!("Expected at most one revision line.", [path]) if revisions.length > 1
    revision = revisions.empty? ? "0" : revisions.first[/\A  revision (0|[1-9]\d{0,3})\z/n, 1]
    fail!("Malformed revision line.", [path]) unless revision
    revision == "0" ? version : "#{version}_#{revision}"
  end

  # Removes the one standard bottle block (and the blank line after it) that `brew pr-pull`
  # writes, after checking it line by line. Returns the content without it.
  def strip_bottle_block(content, path, repository)
    lines = content.b.split("\n", -1)
    starts = lines.each_index.select { |i| lines[i] == "  bottle do" }
    fail!("Expected exactly one standard bottle block.", [path]) unless starts.one?
    start = starts.first
    finish = (start + 1...lines.length).find { |i| lines[i] == "  end" }
    fail!("The bottle block is not terminated.", [path]) unless finish
    fail!("Expected a blank line after the bottle block.", [path]) unless lines[finish + 1] == ""
    pkg = "#{File.basename(path, '.rb')}-#{formula_version(lines, path)}"
    root = "    root_url \"https://github.com/#{repository}/releases/download/#{pkg}\""
    body = lines[(start + 1)...finish]
    fail!("The bottle block must start with the expected root_url.", [path, body.first]) unless body.shift == root
    body.shift if body.first&.match?(/\A    rebuild [1-9]\d{0,3}\z/n)
    sha_line = /\A    sha256 cellar: :any(?:_skip_relocation)?, [a-z0-9_]+: "[0-9a-f]{64}"\z/n
    fail!("The bottle block has no sha256 line.", [path]) if body.empty?
    bad = body.reject { |line| line.match?(sha_line) }
    fail!("The bottle block has a line outside the strict grammar.", [path, *bad]) unless bad.empty?
    (lines[0...start] + lines[(finish + 2)..]).join("\n")
  end

  def verify(opts)
    path = bundle_path(opts[:bundle_dir])
    header = bundle_header(path)
    live, pr_head = fetch_live(opts[:remote], opts[:pull_request])
    fail!("The pull request head is not head_sha.", [pr_head]) unless pr_head == opts[:head_sha]
    fail!(REDISPATCH, [header[:prerequisite], live]) unless header[:prerequisite] == live

    tip = fetch_bundle(path, header[:tip])
    commits = linear_commits(live, tip)
    pr_commits = git("rev-list", "--count", "#{live}..#{pr_head}").strip.to_i
    if commits.length > MAX_COMMITS || commits.length > pr_commits + 1
      fail!("The bundle has #{commits.length} commits; the limit is min(#{MAX_COMMITS}, " \
            "pull request commits + 1 = #{pr_commits + 1}).")
    end
    changes = commits.to_h { |commit| [commit, changed_files(commit)] }

    files = name_set(live, tip)
    pr_files = name_set("#{live}...#{pr_head}")
    fail!("The bundle changes different files from the pull request.", files + ["--"] + pr_files) unless files == pr_files

    before_bottle = "#{tip}^"
    files.each do |file|
      head_content = blob_or_nil(pr_head, file)
      fail!("A changed formula does not exist at head_sha.", [file]) unless head_content
      unless blob(before_bottle, file) == head_content
        fail!("Before the bottle commit, a formula differs from the pull request head.", [file])
      end
    end
    changes.fetch(tip).each do |file|
      tip_content = blob(tip, file)
      stripped = strip_bottle_block(tip_content, file, opts[:repository])
      fail!("The bottle commit changes more than the bottle block.", [file]) unless stripped == blob(before_bottle, file)
      fail!("Without its bottle block, a formula differs from head_sha.", [file]) unless stripped == blob(pr_head, file)
    end
    { tip: tip, base: live, commits: commits }
  end

  def main(argv)
    opts = parse_args(argv)
    result = verify(opts)
    subjects = result[:commits].map { |c| git("log", "-1", "--format=%H %s", c).chomp }
    print_untrusted("Verified #{result[:commits].length} commit(s) on top of main #{result[:base]}:", subjects)
    puts "Bundle tip: #{result[:tip]}"
    output = ENV["GITHUB_OUTPUT"]
    File.open(output, "a") { |f| f.puts "tip=#{result[:tip]}" } if output && !output.empty?
    0
  rescue Failure => e
    print_untrusted("Details (untrusted):", e.untrusted) unless e.untrusted.empty?
    puts "::error::#{e.message} See RELEASING.md."
    1
  rescue StandardError => e
    # The message could quote untrusted input, so only the class is printed.
    puts "::error::Bundle verification stopped on an unexpected #{e.class}. See RELEASING.md."
    1
  end
end

exit(VerifyPublishBundle.main(ARGV.dup)) if $PROGRAM_NAME == __FILE__
