package main

import (
	"log"
	"os"
	"regexp"
	"strings"
)

// A place that states a fact, as the groups that the pattern captures.
type place struct{ file, pattern string }

// Facts that several files must state for themselves. The first place decides.
var facts = []struct {
	name   string
	places []place
}{
	{"oldest macOS", []place{
		{"app/Info.plist", `LSMinimumSystemVersion</key>\s*<string>(\d+)\.0<`},
		{".cargo/config.toml", `MACOSX_DEPLOYMENT_TARGET = "(\d+)\.0"`},
		{"app/Package.swift", `\.macOS\(broker \? \.v\d+ : \.v(\d+)\)`},
		{"app/Sources/Kafes/DockAppBundle.swift", `"LSMinimumSystemVersion": "(\d+)\.0"`},
		{"scripts/build.sh", `-mmacosx-version-min=(\d+)\.0`},
		{"scripts/check-bundle.sh", `direct\|safari\) minimum=(\d+)\.0`},
		{".github/workflows/release.yml", `Apple Silicon and macOS (\d+) `},
		{"README.md", `Apple Silicon with macOS (\d+) `},
		{"README.md", `badge/macOS-(\d+)%2B`},
	}},
	{"oldest macOS with Tailcat", []place{
		{"scripts/build-tailcat.sh", `\nMACOSX_DEPLOYMENT_TARGET=(\d+)\.0`},
		{"scripts/build.sh", `cut -d\. -f1\)" -ge (\d+)`},
		{"docs/building.md", `helper you also need macOS (\d+) `},
		{"docs/tailcat.md", `It needs macOS (\d+) `},
	}},
	{"Tailcat helper", []place{
		{"scripts/build-tailcat.sh", `tailcat@v(\S+)`},
		{".github/actions/windows-host/action.yml", `TAILCAT_VERSION: v(\S+)`},
	}},
	{"Tailcat helper checksum", []place{
		{"scripts/build-tailcat.sh", `'(h1:\S+)'`},
		{".github/actions/windows-host/action.yml", `TAILCAT_SUM: '(h1:\S+)'`},
	}},
	{"Tailcat server", []place{
		{"scripts/build-tailcat-server.sh", `tailcat@v(\S+)`},
		{"scripts/build-setup.sh", `\nversion=(\S+)`},
		{"docs/tailcat.md", `\[Tailcat (\S+) server\]`},
		{"docs/tailcat.md", `tailcat/tree/v([\d.]+)\)`},
	}},
	{"Go", []place{
		{".github/workflows/ci.yml", `GO_VERSION: '1\.(\d+)\.(\d+)'`},
		{".github/workflows/release.yml", `GO_VERSION: '1\.(\d+)\.(\d+)'`},
		{".github/workflows/ios.yml", `GO_VERSION: '1\.(\d+)\.(\d+)'`},
		{"scripts/build.sh", `\(\$2 == (\d+) && \$3 \+ 0 >= (\d+)\)`},
		{"docs/building.md", `Go 1\.(\d+)\.(\d+) or later`},
	}},
	{"Rust", []place{
		{"rust-toolchain.toml", `channel = "([\d.]+)"`},
		{"scripts/build-windows.sh", `\nrust=(\S+)`},
	}},
	{"Windows helper target", []place{
		{"rust-toolchain.toml", `targets = \["([^"]+)"\]`},
		{"scripts/build-windows.sh", `\ntarget=(\S+)`},
	}},
	{"Swift", []place{
		{"app/Package.swift", `swift-tools-version: (\S+)`},
		{"docs/building.md", `Swift (\S+) or later, and Rust`},
	}},
	{"bundle ID", []place{
		{"app/Info.plist", `CFBundleIdentifier</key>\s*<string>([^<]+)<`},
		{".github/workflows/release.yml", `Preferences/([\w.]+)\.plist`},
		{"docs/entra.md", `Kafes's own bundle ID, ` + "`([^`]+)`"},
		{"docs/entra.md", "`msauth\\.(dev[^`]+)://auth`"},
	}},
	{"RemoteApp settings", []place{
		{"windows/setup.ps1", `(?:allowList|policy) -Name (\w+) -Value (\d) -Type DWord`},
		{"windows/enable-remoteapp.reg", `"(\w+)"=dword:0{7}(\d)`},
	}},
	{"RemoteApp registry keys", []place{
		{"windows/setup.ps1", `\$(?:allowList|policy) = 'HKLM:([^']+)'`},
		{"windows/enable-remoteapp.reg", `\[HKEY_LOCAL_MACHINE([^\]]+)\]`},
	}},
}

func checkFacts() {
	for _, fact := range facts {
		var want string
		for _, place := range fact.places {
			text, err := os.ReadFile(place.file)
			if err != nil {
				log.Fatal(err)
			}
			var found []string
			for _, match := range regexp.MustCompile(place.pattern).FindAllStringSubmatch(string(text), -1) {
				found = append(found, strings.Join(match[1:], "."))
			}
			got := strings.Join(found, ", ")
			if got == "" {
				log.Fatalf("%s: no longer states the %s where check-facts.go looks: %s", place.file, fact.name, place.pattern)
			}
			if want == "" {
				want = got
			}
			if got != want {
				log.Fatalf("%s: %s is %s, but %s in %s", place.file, fact.name, got, want, fact.places[0].file)
			}
		}
	}
}
