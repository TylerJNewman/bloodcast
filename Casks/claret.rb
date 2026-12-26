cask "claret" do
  version "0.8.2"
  sha256 "666a742d4b92f7ddab3191f21ae93649ec7b183db36dec32356227251600847d"

  url "https://github.com/TylerJNewman/claret/releases/download/v#{version}/Claret-v#{version}-macos-arm64.zip"
  name "Claret"
  desc "Fast app launcher and Spotlight-free file search written in Blood"
  homepage "https://github.com/TylerJNewman/claret"

  depends_on arch: :arm64
  depends_on macos: ">= :sequoia"

  app "Claret.app"
  binary "#{appdir}/Claret.app/Contents/MacOS/claret"

  postflight do
    system_command "/usr/bin/xattr",
                   args:         ["-dr", "com.apple.quarantine", "#{appdir}/Claret.app"],
                   must_succeed: false
  end

  uninstall quit: "com.tylerjnewman.claret"

  zap trash: [
    "~/.config/claret",
    "~/.local/state/claret",
    "~/Library/LaunchAgents/com.tylerjnewman.claret.plist",
    "~/Library/Logs/claret.log",
  ]

  caveats <<~EOS
    Claret is ad-hoc signed; this cask clears the quarantine attribute automatically.
    To use Cmd+Space, disable Show Spotlight search in System Settings > Keyboard > Keyboard Shortcuts > Spotlight.
    Press Cmd+, in Claret (or click Edit Config in the menu bar) to customize theme, hotkey, folders, and commands.
  EOS
end
