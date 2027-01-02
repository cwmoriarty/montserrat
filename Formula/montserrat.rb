class Montserrat < Formula
  desc "Read/write ext2/3/4 and NTFS plus read-only Linux/Apple filesystems for macOS"
  homepage "https://monsterrat.app"
  url "https://github.com/cwmoriarty/montserrat/releases/download/v2.2.1/montserrat-universal-v2.2.1.tar.gz"
  sha256 "1111e32572fcdcfed0a654c7d2dfaebdca7766dccddc127e5fcd2294f069bee4"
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
    (prefix/"engines").install Dir[src_root/"engines/*"]
    (prefix/"conf").install Dir[src_root/"conf/*"]
    (prefix/"FSKit").install Dir[src_root/"FSKit/*"]
    prefix.install src_root/"THIRD_PARTY_LICENSES.txt" if (src_root/"THIRD_PARTY_LICENSES.txt").exist?
    (prefix/"LICENSES").install Dir[src_root/"LICENSES/*"] if (src_root/"LICENSES").exist?
    generate_completions_from_executable(bin/"montserrat", "completions")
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
