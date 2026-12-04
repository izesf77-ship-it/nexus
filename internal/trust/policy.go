// Package trust turns observable facts into a restriction level and a set of
// published limits.
//
// It is not a social score. The number is internal, capped, and made of things
// a person can understand: is the email proven, how old is the account, did
// moderators uphold reports, did the account trip rate limits. The API exposes
// the level, the reason and the limits — never a mysterious rating.
package trust

import (
	"encoding/json"
	"fmt"
	"os"
	"time"
)

type Level string

const (
	LevelNew        Level = "new"
	LevelNormal     Level = "normal"
	LevelRestricted Level = "restricted"
	LevelBlocked    Level = "blocked"
)

func (l Level) Valid() bool {
	switch l {
	case LevelNew, LevelNormal, LevelRestricted, LevelBlocked:
		return true
	}
	return false
}

// Limits are the per-level budgets. They are deliberately generous for normal
// accounts: a limit a person can feel is a bug, a limit only a script hits is
// the point.
type Limits struct {
	MessagesPerMinute      int `json:"messages_per_minute"`
	MessagesPerHour        int `json:"messages_per_hour"`
	MessagesPerDay         int `json:"messages_per_day"`
	NewChatsPerDay         int `json:"new_chats_per_day"`
	ContactsPerDay         int `json:"contacts_per_day"`
	ReportsPerDay          int `json:"reports_per_day"`
	GroupMessagesPerMinute int `json:"group_messages_per_minute"`
}

// Policy is the single place limits live. A deployment can override it with a
// JSON file pointed to by NEXUS_POLICY_FILE; no limit is buried in a handler.
type Policy struct {
	NewAccountAge      time.Duration    `json:"-"`
	NewAccountAgeHours int              `json:"new_account_age_hours"`
	NormalScore        int              `json:"normal_score"`
	RestrictedScore    int              `json:"restricted_score"`
	MaxUpheldReports   int              `json:"max_upheld_reports"`
	ReportWindowHours  int              `json:"report_window_hours"`
	Levels             map[Level]Limits `json:"levels"`
}

func DefaultPolicy() Policy {
	return Policy{
		NewAccountAge:      24 * time.Hour,
		NewAccountAgeHours: 24,
		NormalScore:        50,
		RestrictedScore:    20,
		MaxUpheldReports:   3,
		ReportWindowHours:  24 * 90,
		Levels: map[Level]Limits{
			LevelNew: {
				MessagesPerMinute: 10, MessagesPerHour: 100, MessagesPerDay: 300,
				NewChatsPerDay: 20, ContactsPerDay: 30, ReportsPerDay: 5,
				GroupMessagesPerMinute: 3,
			},
			LevelNormal: {
				MessagesPerMinute: 60, MessagesPerHour: 1000, MessagesPerDay: 5000,
				NewChatsPerDay: 100, ContactsPerDay: 200, ReportsPerDay: 20,
				GroupMessagesPerMinute: 10,
			},
			LevelRestricted: {
				MessagesPerMinute: 3, MessagesPerHour: 20, MessagesPerDay: 60,
				NewChatsPerDay: 2, ContactsPerDay: 5, ReportsPerDay: 2,
				GroupMessagesPerMinute: 1,
			},
			LevelBlocked: {},
		},
	}
}

// LoadPolicy overlays a JSON file on the defaults. Only fields present in the
// file change; a missing level keeps its default, and a present level may set
// a subset of its limits.
func LoadPolicy(path string) (Policy, error) {
	p := DefaultPolicy()
	if path == "" {
		return p, nil
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return p, fmt.Errorf("policy file: %w", err)
	}
	var file struct {
		NewAccountAgeHours *int                     `json:"new_account_age_hours"`
		NormalScore        *int                     `json:"normal_score"`
		RestrictedScore    *int                     `json:"restricted_score"`
		MaxUpheldReports   *int                     `json:"max_upheld_reports"`
		ReportWindowHours  *int                     `json:"report_window_hours"`
		Levels             map[string]limitsOverlay `json:"levels"`
	}
	if err := json.Unmarshal(raw, &file); err != nil {
		return p, fmt.Errorf("policy file: %w", err)
	}
	if file.NewAccountAgeHours != nil {
		p.NewAccountAgeHours = *file.NewAccountAgeHours
		p.NewAccountAge = time.Duration(*file.NewAccountAgeHours) * time.Hour
	}
	if file.NormalScore != nil {
		p.NormalScore = *file.NormalScore
	}
	if file.RestrictedScore != nil {
		p.RestrictedScore = *file.RestrictedScore
	}
	if file.MaxUpheldReports != nil {
		p.MaxUpheldReports = *file.MaxUpheldReports
	}
	if file.ReportWindowHours != nil {
		p.ReportWindowHours = *file.ReportWindowHours
	}
	for name, overlay := range file.Levels {
		level := Level(name)
		if !level.Valid() {
			return p, fmt.Errorf("policy file: unknown level %q", name)
		}
		base := p.Levels[level]
		overlay.apply(&base)
		p.Levels[level] = base
	}
	if p.NewAccountAge <= 0 || p.NormalScore <= 0 || p.RestrictedScore < 0 {
		return p, fmt.Errorf("policy file: invalid thresholds")
	}
	return p, nil
}

type limitsOverlay struct {
	MessagesPerMinute      *int `json:"messages_per_minute"`
	MessagesPerHour        *int `json:"messages_per_hour"`
	MessagesPerDay         *int `json:"messages_per_day"`
	NewChatsPerDay         *int `json:"new_chats_per_day"`
	ContactsPerDay         *int `json:"contacts_per_day"`
	ReportsPerDay          *int `json:"reports_per_day"`
	GroupMessagesPerMinute *int `json:"group_messages_per_minute"`
}

func (o limitsOverlay) apply(l *Limits) {
	if o.MessagesPerMinute != nil {
		l.MessagesPerMinute = *o.MessagesPerMinute
	}
	if o.MessagesPerHour != nil {
		l.MessagesPerHour = *o.MessagesPerHour
	}
	if o.MessagesPerDay != nil {
		l.MessagesPerDay = *o.MessagesPerDay
	}
	if o.NewChatsPerDay != nil {
		l.NewChatsPerDay = *o.NewChatsPerDay
	}
	if o.ContactsPerDay != nil {
		l.ContactsPerDay = *o.ContactsPerDay
	}
	if o.ReportsPerDay != nil {
		l.ReportsPerDay = *o.ReportsPerDay
	}
	if o.GroupMessagesPerMinute != nil {
		l.GroupMessagesPerMinute = *o.GroupMessagesPerMinute
	}
}

// LimitsFor returns the budget for a level, falling back to the restricted set
// if the policy is missing an entry.
func (p Policy) LimitsFor(level Level) Limits {
	if l, ok := p.Levels[level]; ok {
		return l
	}
	return p.Levels[LevelRestricted]
}
