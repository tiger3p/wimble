#!/usr/bin/env sh
# Render a deterministic Homebrew formula (`Formula/wimble.rb`) from verified
# release SHA-256 digests (`darwin-arm64`, `linux-x86_64`, `linux-arm64`).
#
# Usage:
#   ./scripts/render-homebrew-formula.sh \
#     --version 0.2.2 \
#     --darwin-arm64-sha256 <hex> \
#     --linux-x86_64-sha256 <hex> \
#     --linux-arm64-sha256 <hex> \
#     [--repo tiger3p/wimble] \
#     [--output Formula/wimble.rb]

set -eu

VERSION=""
REPO="tiger3p/wimble"
SHA_DARWIN_ARM64=""
SHA_LINUX_X86_64=""
SHA_LINUX_ARM64=""
OUTPUT=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      VERSION="${2:?--version requires value}"
      shift 2
      ;;
    --repo)
      REPO="${2:?--repo requires owner/name}"
      shift 2
      ;;
    --darwin-arm64-sha256)
      SHA_DARWIN_ARM64="${2:?--darwin-arm64-sha256 requires hex}"
      shift 2
      ;;
    --linux-x86_64-sha256)
      SHA_LINUX_X86_64="${2:?--linux-x86_64-sha256 requires hex}"
      shift 2
      ;;
    --linux-arm64-sha256)
      SHA_LINUX_ARM64="${2:?--linux-arm64-sha256 requires hex}"
      shift 2
      ;;
    --output)
      OUTPUT="${2:?--output requires path}"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

VERSION="${VERSION#v}"
if [ -z "$VERSION" ]; then
  echo "--version is required" >&2
  exit 2
fi

check_sha() {
  name="$1"
  val="$(printf '%s' "$2" | tr 'A-F' 'a-f')"
  case "$val" in
    *[!0-9a-f]*|'')
      echo "Invalid $name: '$val'" >&2
      exit 1
      ;;
  esac
  if [ "${#val}" -ne 64 ]; then
    echo "Invalid $name length (${#val}, expected 64)" >&2
    exit 1
  fi
  printf '%s' "$val"
}

SHA_DARWIN_ARM64="$(check_sha --darwin-arm64-sha256 "$SHA_DARWIN_ARM64")"
SHA_LINUX_X86_64="$(check_sha --linux-x86_64-sha256 "$SHA_LINUX_X86_64")"
SHA_LINUX_ARM64="$(check_sha --linux-arm64-sha256 "$SHA_LINUX_ARM64")"

render() {
  cat <<EOF
class Wimble < Formula
  desc "Pure-Zig embedded full-text, vector (HNSW/sparse), and aggregation search engine"
  homepage "https://github.com/${REPO}"
  version "${VERSION}"
  license "MIT"

  on_macos do
    on_arm do
      url "https://github.com/${REPO}/releases/download/v${VERSION}/wimble-${VERSION}-darwin-arm64.tar.gz"
      sha256 "${SHA_DARWIN_ARM64}"
    end
  end

  on_linux do
    on_intel do
      url "https://github.com/${REPO}/releases/download/v${VERSION}/wimble-${VERSION}-linux-x86_64.tar.gz"
      sha256 "${SHA_LINUX_X86_64}"
    end
    on_arm do
      url "https://github.com/${REPO}/releases/download/v${VERSION}/wimble-${VERSION}-linux-arm64.tar.gz"
      sha256 "${SHA_LINUX_ARM64}"
    end
  end

  def install
    bin.install "bin/wimble"
    lib.install Dir["lib/libwimble.*"]
    include.install Dir["include/*.h"]

    pkgshare.install "tools" if Dir.exist?("tools")
    if Dir.exist?("share/licenses/wimble")
      (share/"licenses/wimble").install Dir["share/licenses/wimble/*"]
    end

    if (pkgshare/"tools/mcp/wimble-mcp.mjs").exist?
      (bin/"wimble-mcp").write <<~SH
        #!/usr/bin/env sh
        export WIMBLE_BIN="\${WIMBLE_BIN:-#{opt_bin}/wimble}"
        exec node "#{pkgshare}/tools/mcp/wimble-mcp.mjs" "\$@"
      SH
      chmod 0755, bin/"wimble-mcp"
    end
  end

  test do
    ver = shell_output("#{bin}/wimble version")
    assert_match "${VERSION}", ver
    system "#{bin}/wimble", "init", testpath/"idx", "--default"
    (testpath/"doc.json").write('{"id":"1","title":"Zig search","body":"embedded full-text kernel","tags":["zig"]}')
    system "#{bin}/wimble", "add", testpath/"idx", testpath/"doc.json"
    out = shell_output("#{bin}/wimble search #{testpath}/idx zig")
    assert_match '"total_hits":1', out
    system "#{bin}/wimble", "check", testpath/"idx"
  end
end
EOF
}

if [ -n "$OUTPUT" ]; then
  mkdir -p "$(dirname -- "$OUTPUT")"
  render > "$OUTPUT"
else
  render
fi
