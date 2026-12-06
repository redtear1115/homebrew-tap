class Marsdawn < Formula
  desc "Command-line Markdown to PDF renderer"
  homepage "https://marsdawn.southern-light.dev"
  url "https://github.com/redtear1115/mars-dawn-kit/archive/refs/tags/0.7.10.tar.gz"
  sha256 "2276cc8b9a7cb06ccc4e1d5e17e38a5c04368101c64623f3515b10dcaa7c2f8a"
  license "Apache-2.0"
  head "https://github.com/redtear1115/mars-dawn-kit.git", branch: "main"

  bottle do
    root_url "https://github.com/redtear1115/homebrew-tap/releases/download/marsdawn-0.7.10"
    rebuild 1
    sha256 cellar: :any_skip_relocation, arm64_sequoia: "a571d041386630950881629845ecc37bf288a9c67c5eb0bd5032fc9ad42f7685"
  end

  depends_on xcode: ["26.0", :build]
  depends_on macos: :sequoia

  def install
    system "swift", "build", "--disable-sandbox", "-c", "release", "--product", "marsdawn"
    # SwiftPM finds the renderer's resources (preview page, KaTeX, Mermaid) in bundles next to
    # the executable. Some Swift versions look beside a symlink rather than its target, so bin
    # gets a script that execs the real binary in libexec, where the bundles are.
    libexec.install ".build/release/marsdawn", *Dir[".build/release/*.bundle"]
    bin.write_exec_script libexec/"marsdawn"
    # The exec script only becomes executable once the install finishes, so ask the binary itself.
    generate_completions_from_executable(libexec/"marsdawn", "--generate-completion-script")
  end

  def caveats
    <<~EOS
      `marsdawn export` renders on its own and needs nothing else installed.
      `marsdawn open` hands documents to the MarsDawn app (macOS 26 or later),
      from the Mac App Store: https://apps.apple.com/app/id6812925073
      Agents: run `marsdawn skill --install` to write the matching skill to
      ~/.claude/skills/marsdawn/SKILL.md.
    EOS
  end

  test do
    # `brew test` runs in a sandbox that denies the Mach lookups WebKit needs to start its helper
    # processes, so exporting a PDF cannot work here, though it does outside the sandbox. This test
    # covers what can run in it: the version, argument checks and the JSON error contract.
    assert_equal version.to_s, shell_output("#{bin}/marsdawn --version").strip

    output = shell_output("#{bin}/marsdawn export missing.md --json", 2)
    assert_equal "input_not_found", JSON.parse(output)["error"]

    (testpath/"doc.md").write "# Title\n"
    (testpath/"out.pdf").write "keep"
    output = shell_output("#{bin}/marsdawn export doc.md -o out.pdf --json", 4)
    assert_equal "output_exists", JSON.parse(output)["error"]
    assert_equal "keep", (testpath/"out.pdf").read

    ENV["MARSDAWN_APP_PATH"] = testpath/"Nonexistent.app"
    output = shell_output("#{bin}/marsdawn open doc.md --json", 3)
    assert_equal "app_not_installed", JSON.parse(output)["error"]
  end
end
