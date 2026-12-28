# Homebrew Cask template for WaveSearch (tracked in issue #27).
# Populate `sha256` from `dist/WaveSearch-0.0.1-1-unsigned/SHA256SUMS` once the
# GitHub Release DMG is published. Remove the unsigned caveat once Developer ID
# notarization (#11) ships.
cask "wavesearch" do
  version "0.0.1"
  sha256 :no_check # Replace with published DMG SHA-256 before submitting to a tap

  url "https://github.com/43curious/wavesearch/releases/download/v#{version}/WaveSearch-#{version}-1-universal-unsigned.dmg"
  name "WaveSearch"
  desc "Fast, native sound effects library search and auditioning app"
  homepage "https://github.com/43curious/wavesearch"

  depends_on macos: ">= :sonoma"

  app "WaveSearch.app"

  zap trash: [
    "~/Library/Containers/eus.castro.wavesearch",
  ]

  caveats <<~EOS
    WaveSearch #{version} is an unsigned alpha build (ad-hoc signed).
    On first launch, open System Settings -> Privacy & Security -> Open Anyway
    if macOS blocks execution.
  EOS
end
