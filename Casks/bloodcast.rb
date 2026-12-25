cask "bloodcast" do
  version "0.6.0"
  sha256 "5bf9620623ff64215db5dd2063acdcc83832313d028d4fa84b43dbe7f7f48942"

  url "https://github.com/TylerJNewman/bloodcast/releases/download/v#{version}/BloodCast-v#{version}-macos-arm64.zip"
  name "BloodCast"
  desc "Fast app launcher and Spotlight-free file search written in Blood"
  homepage "https://github.com/TylerJNewman/bloodcast"

  depends_on arch: :arm64
  depends_on macos: ">= :sequoia"

  app "BloodCast.app"
  binary "#{appdir}/BloodCast.app/Contents/MacOS/bloodcast"

  postflight do
    system_command "/usr/bin/xattr",
                   args:         ["-dr", "com.apple.quarantine", "#{appdir}/BloodCast.app"],
                   must_succeed: false
  end

  uninstall quit: "com.bloodcast.launcher"

  zap trash: [
    "~/.config/bloodcast",
    "~/.local/state/bloodcast",
    "~/Library/LaunchAgents/com.bloodcast.launcher.plist",
    "~/Library/Logs/bloodcast.log",
  ]

  caveats <<~EOS
    BloodCast is ad-hoc signed; this cask clears the quarantine attribute automatically.
    To use Cmd+Space, disable Show Spotlight search in System Settings > Keyboard > Keyboard Shortcuts > Spotlight.
    Press Cmd+, in BloodCast (or click Edit Config in the menu bar) to customize theme, hotkey, folders, and commands.
  EOS
end
