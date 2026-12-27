cask "usage-dock" do
  version "2.1"
  sha256 "c15d2ea9ff4be3824f44817d31dc587352427236db37a8b637b44e7d474a3fb3"

  url "https://github.com/baekjy737/usage-dock/releases/download/v#{version}/Usage-Dock.zip"
  name "Usage Dock"
  desc "Shows Claude and Gemini usage limits in the menu bar"
  homepage "https://github.com/baekjy737/usage-dock"

  depends_on arch: :arm64
  depends_on macos: :sonoma

  app "Usage Dock.app"

  uninstall quit: "local.claude-usage"

  zap trash: "~/Library/Preferences/local.claude-usage.plist"

  caveats <<~EOS
    Apple 개발자 서명이 없는 앱이라 처음 열 때 막힘.
    시스템 설정 > 개인정보 보호 및 보안에서 "그래도 열기"를 누르면 됨.
  EOS
end
