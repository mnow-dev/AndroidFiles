cask "androidfiles" do
  version "0.4.0"
  sha256 "7903c5ae9dfc54ea7dc33d1783d9115c742bc42d05135eef3bf3d02033142a1d"

  url "https://github.com/mnow-dev/AndroidFiles/releases/download/v#{version}/AndroidFiles-v#{version}-macos.dmg"
  name "AndroidFiles"
  desc "Fast, reliable Android phone backups & space cleanup over ADB"
  homepage "https://github.com/mnow-dev/AndroidFiles"

  livecheck do
    url :url
    strategy :github_latest
  end

  app "AndroidFiles.app"

  zap trash: [
    "~/Library/Application Support/AndroidFiles",
    "~/Library/Preferences/dev.mnow.androidfiles.plist",
  ]
end
