class Montserrat < Formula
  desc "Native read/write ext4, XFS, Btrfs, and NTFS tool for modern macOS"
  homepage "https://monsterrat.app"
  url "https://github.com/cwmoriarty/montserrat/releases/download/v1.7.1/montserrat-universal-v1.7.1.tar.gz"
  sha256 "e7adf647bc2df0487d2afc82a58b6a7cf0b19a50a655d98808ba1918ab82817c"
  license "MIT"

  head do
    url "https://github.com/cwmoriarty/montserrat.git", branch: "main"
    depends_on xcode: ["15.0", :build]
  end

  depends_on macos: :ventura

  def install
    if build.head?
      ENV["MONTSERRAT_SWIFT_DISABLE_SANDBOX"] = "1"
      system "./scripts/build.sh"
      src_root = Pathname.pwd/"dist"
    else
      src_root = Pathname.pwd
    end

    bin.install src_root/"bin/montserrat"
    bin.install src_root/"bin/montserratd" if (src_root/"bin/montserratd").exist?
    (prefix/"engines").install Dir[src_root/"engines/*"]
    (prefix/"conf").install Dir[src_root/"conf/*"]
    (prefix/"FSKit").install Dir[src_root/"FSKit/*"]
  end

  def caveats
    <<~EOS
      Montserrat uses Apple FSKit on macOS 15.4+ or FUSE-T on macOS 13+.
      To install FUSE-T:
        brew install --cask macos-fuse-t/homebrew-cask/fuse-t

      To install the signed & notarized menu bar app instead:
        brew install --cask cwmoriarty/tap/montserrat
    EOS
  end

  test do
    assert_match "montserrat version", shell_output("#{bin}/montserrat --version")
    assert_match "Montserrat Engine", shell_output("#{bin}/montserrat engines")
  end
end
