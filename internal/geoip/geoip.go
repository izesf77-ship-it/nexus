// Package geoip turns an IP address into an approximate place, and nothing
// more.
//
// The messenger never stores or shows the address itself: a notification says
// "Москва, Россия" or says nothing at all. The lookup is local — a MaxMind
// format database on disk, which both GeoLite2 and the free DB-IP Lite
// releases provide — so no user's address is sent to a third-party service to
// be geolocated.
//
// When no database is configured the resolver is honest about it: Lookup
// returns false, the caller omits the line, and no city is invented.
package geoip

import (
	"fmt"
	"net"
	"net/netip"
	"os"
	"strings"

	"github.com/oschwald/maxminddb-golang/v2"
)

// Location is what a database can actually claim. Precision is "city" when
// the record carried a city name, "country" when only the country was known.
type Location struct {
	City        string
	Region      string
	Country     string
	CountryCode string
	Precision   string
}

// Describe renders the location for a person, without ever pretending to more
// precision than the record had.
func (l Location) Describe() string {
	switch {
	case l.City != "" && l.Country != "":
		return l.City + ", " + l.Country
	case l.City != "":
		return l.City
	case l.Country != "":
		return l.Country
	default:
		return ""
	}
}

// Resolver is the only thing the rest of the server knows about geolocation.
type Resolver interface {
	Name() string
	Lookup(ip net.IP) (Location, bool)
}

// None is the default: no database, no claims.
type None struct{}

func (None) Name() string { return "none" }
func (None) Lookup(net.IP) (Location, bool) {
	return Location{}, false
}

// MaxMind reads a GeoLite2-City or DB-IP City Lite database.
type MaxMind struct {
	reader *maxminddb.Reader
	name   string
}

// Open opens a .mmdb file. The file is memory-mapped by the reader, so it is
// shared by every request and must not be replaced in place while the process
// runs; deploy a new file and restart.
func Open(path string) (*MaxMind, error) {
	info, err := os.Stat(path)
	if err != nil {
		return nil, fmt.Errorf("geoip database: %w", err)
	}
	if info.IsDir() {
		return nil, fmt.Errorf("geoip database %s is a directory", path)
	}
	reader, err := maxminddb.Open(path)
	if err != nil {
		return nil, fmt.Errorf("geoip database: %w", err)
	}
	return &MaxMind{reader: reader, name: "maxmind"}, nil
}

func (m *MaxMind) Name() string { return m.name }

func (m *MaxMind) Close() error {
	if m == nil || m.reader == nil {
		return nil
	}
	return m.reader.Close()
}

// record mirrors the subset of the MaxMind schema both databases populate.
type record struct {
	City struct {
		Names map[string]string `maxminddb:"names"`
	} `maxminddb:"city"`
	Subdivisions []struct {
		Names map[string]string `maxminddb:"names"`
	} `maxminddb:"subdivisions"`
	Country struct {
		Names   map[string]string `maxminddb:"names"`
		ISOCode string            `maxminddb:"iso_code"`
	} `maxminddb:"country"`
}

func (m *MaxMind) Lookup(ip net.IP) (Location, bool) {
	if m == nil || m.reader == nil || ip == nil {
		return Location{}, false
	}
	addr, ok := netip.AddrFromSlice(ip)
	if !ok {
		return Location{}, false
	}
	// A private or loopback address has no meaningful location; the database
	// would answer with the country of the reserved block.
	if !addr.IsGlobalUnicast() || addr.IsPrivate() || addr.IsLoopback() {
		return Location{}, false
	}
	res := m.reader.Lookup(addr.Unmap())
	if !res.Found() {
		return Location{}, false
	}
	var rec record
	if err := res.Decode(&rec); err != nil {
		return Location{}, false
	}
	loc := Location{
		City:        pick(rec.City.Names),
		Country:     pick(rec.Country.Names),
		CountryCode: strings.ToUpper(rec.Country.ISOCode),
	}
	if len(rec.Subdivisions) > 0 {
		loc.Region = pick(rec.Subdivisions[0].Names)
	}
	if loc.City != "" {
		loc.Precision = "city"
	} else if loc.Country != "" {
		loc.Precision = "country"
	}
	if loc.Precision == "" {
		return Location{}, false
	}
	return loc, true
}

// pick prefers the Russian name, falls back to English, then to whatever the
// database has. The letters must read naturally in a Russian interface.
func pick(names map[string]string) string {
	for _, lang := range []string{"ru", "en"} {
		if v := strings.TrimSpace(names[lang]); v != "" {
			return v
		}
	}
	for _, v := range names {
		if v = strings.TrimSpace(v); v != "" {
			return v
		}
	}
	return ""
}

// FromEnv builds the resolver named by NEXUS_GEOIP_DB. An unset variable is
// not an error: the product works without location and says so by omission.
func FromEnv() (Resolver, error) {
	path := strings.TrimSpace(os.Getenv("NEXUS_GEOIP_DB"))
	if path == "" {
		return None{}, nil
	}
	return Open(path)
}
