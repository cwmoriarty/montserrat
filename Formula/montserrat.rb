class Montserrat < Formula
  desc "Native read/write ext4, XFS, Btrfs, and NTFS tool for modern macOS"
  homepage "https://monsterrat.app"
  url "https://github.com/cwmoriarty/montserrat/releases/download/v1.6.1/montserrat-universal-v1.6.1.tar.gz"
  sha256 "41917ce0872fcef17a6be169130cb860f0ce663d6ce97d83123f4fc7dc33e946"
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
