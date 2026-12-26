class Montserrat < Formula
  desc "Native read/write ext4, XFS, Btrfs, and NTFS tool for modern macOS"
  homepage "https://monsterrat.app"
  url "https://github.com/cwmoriarty/montserrat/releases/download/v1.7.2/montserrat-universal-v1.7.2.tar.gz"
  sha256 "a4ba6ff34c02b479f15e71e5c7fe7fe40948c126c80feae57e9516ce92a85399"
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
    prefix.install src_root/"THIRD_PARTY_LICENSES.txt" if (src_root/"THIRD_PARTY_LICENSES.txt").exist?
    (prefix/"LICENSES").install Dir[src_root/"LICENSES/*"] if (src_root/"LICENSES").exist?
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
