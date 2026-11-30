package version

import "runtime/debug"

// Version is overridden at build time:
//
//	go build -ldflags "-X github.com/nexusgram/nexus/internal/platform/version.version=1.2.3"
var version = "0.1.0-dev"

// String returns the build version, enriched with the VCS revision when the
// binary was built from a git checkout.
func String() string {
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, s := range info.Settings {
			if s.Key == "vcs.revision" && len(s.Value) >= 7 {
				return version + "+" + s.Value[:7]
			}
		}
	}
	return version
}
