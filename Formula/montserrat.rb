class Montserrat < Formula
  desc "Native read/write ext4, XFS, Btrfs, and NTFS tool for modern macOS"
  homepage "https://github.com/cwmoriarty/montserrat"
  url "https://github.com/cwmoriarty/montserrat/archive/refs/tags/v1.5.0.tar.gz"
  sha256 "a609a178f02bbe662b3931f71cb8dd8a4e8453f586c1866b594387a19c2505e1"
  license "MIT"
  head "https://github.com/cwmoriarty/montserrat.git", branch: "main"

  depends_on xcode: ["15.0", :build]
  depends_on macos: :ventura

  def install
    ENV["MONTSERRAT_SWIFT_DISABLE_SANDBOX"] = "1"
    system "./scripts/build.sh"
    bin.install "dist/bin/montserrat"
    bin.install "dist/bin/montserratd" if File.exist?("dist/bin/montserratd")
    (prefix/"engines").install Dir["dist/engines/*"]
    (prefix/"conf").install Dir["dist/conf/*"]
    (prefix/"FSKit").install Dir["dist/FSKit/*"]
  end

  def caveats
    <<~EOS
      Montserrat requires FUSE-T (or macOS 15.4+ FSKit) for mounting user-space filesystems.
      If not already installed, run:
        brew install --cask macos-fuse-t/homebrew-cask/fuse-t

      To register and start the background auto-mount daemon:
        sudo montserrat daemon install
    EOS
  end

  test do
    assert_match "montserrat version", shell_output("#{bin}/montserrat --version")
    assert_match "Montserrat Engine", shell_output("#{bin}/montserrat engines")
  end
end
