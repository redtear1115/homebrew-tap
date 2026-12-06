#!/usr/bin/env ruby
# frozen_string_literal: true

require "optparse"

RELEASES = "https://github.com/redtear1115/homebrew-tap/releases/download"
UNKNOWN = "url version: unknown. root_url found: unknown. Expected: unknown."

def check(file, require_bottle)
  lines = File.readlines(file, chomp: true).map(&:rstrip).reject { |line| line.lstrip.start_with?("#") }
  urls = lines.grep(/\A  url\b/)
  version = urls.first[/\A  url (["'])https?:\/\/[^"'\s]+\/archive\/refs\/tags\/(\d+\.\d+\.\d+)\.tar\.gz\1\z/, 2] if urls.one?
  revisions = lines.grep(/\A  revision\b/)
  revision = revisions.first[/\A  revision (0|[1-9]\d*)\z/, 1] if revisions.one?
  name = File.basename(file, ".rb")
  expected = "#{RELEASES}/#{name}-#{version}#{'_' + revision if revision && revision != '0'}" if version

  start = lines.index("  bottle do")
  finish = lines.each_index.find { |i| start && i > start && lines[i] == "  end" }
  body = finish ? lines[(start + 1)...finish] : []
  outside = finish ? lines[0...start] + lines[(finish + 1)..-1] : lines
  root_pattern = /\A    root_url (["'])([^"'\s]+)\1\z/
  roots = body.grep(root_pattern)
  found = lines.grep(/\A\s*root_url/).map { |line| line.strip.sub(/\Aroot_url\s*/, "").sub(/\A(["'])(.*)\1\z/, '\2') }
  details = "url version: #{version || 'unknown'}. root_url found: #{found.empty? ? 'none' : found.join(', ')}. Expected: #{expected || 'unknown'}."

  advice = "Fix the formula layout."
  problem = if !version
    "Expected exactly one top-level url ending in /archive/refs/tags/X.Y.Z.tar.gz"
  elsif lines.any? { |line| line.match?(/\A  version\b/) }
    "Explicit top-level version is unsupported"
  elsif !revisions.empty? && !revision
    "Expected a single integer revision"
  elsif start && !finish
    "Found an unterminated block"
  elsif outside.include?("  bottle do")
    "Expected at most one standard bottle block"
  elsif outside.any? { |line| line.lstrip.start_with?("bottle") }
    "Expected a standard bottle do block"
  elsif outside.any? { |line| line.lstrip.start_with?("root_url") } || (start && !roots.one?)
    "Expected exactly one root_url inside the standard bottle block"
  elsif body.any? { |line| !line.empty? && !line.match?(root_pattern) && !line.match?(/\A    (?:rebuild \d+|sha256 +\S.*)\z/) }
    "Expected only standard root_url, rebuild, or sha256 lines in the bottle block"
  elsif start && body.none? { |line| line.match?(/\A    sha256 +\S/) }
    "Bottle block is missing a sha256 line"
  elsif start && roots.first[root_pattern, 2] != expected
    advice = "Delete the whole bottle block and any revision line in the bump PR. On main, open a PR that removes both and publish it with publish.yml."
    "Bottle root_url does not match the formula version"
  elsif !start && require_bottle
    advice = "A bump PR was probably merged by hand. Open a PR with a harmless formula change so CI builds a bottle, then publish it with publish.yml. See RELEASING.md."
    "Bottle block is missing on main for this version"
  end

  if problem
    puts "::error file=#{file}::#{problem}. #{details} #{advice}"
  else
    message = start ? "The bottle root_url matches." : "Publish this PR with publish.yml and never use the Merge button."
    puts "#{file}: #{details} #{message}"
  end
  problem.nil?
rescue SystemCallError => error
  puts "::error file=#{file}::#{error.message}. #{UNKNOWN} Check the formula path."
  false
end

require_bottle = false
begin
  OptionParser.new { |parser| parser.on("--require-bottle") { require_bottle = true } }.parse!
rescue OptionParser::ParseError => error
  abort "::error file=Formula::#{error.message}. #{UNKNOWN} Check the arguments."
end
files = ARGV.empty? ? Dir.glob("Formula/*.rb") : ARGV
abort "::error file=Formula::No formula files found. #{UNKNOWN} Run from the tap root or pass formula paths." if files.empty?

exit(files.map { |file| check(file, require_bottle) }.all? ? 0 : 1)
