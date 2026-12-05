package mvp

import (
	"encoding/json"
	"testing"
)

func TestValidateAppearance(t *testing.T) {
	good := json.RawMessage(`{"themeID":"nexus","customTheme":null,"defaultBackground":"nexus"}`)
	if err := validateAppearance(good); err != nil {
		t.Fatalf("valid appearance rejected: %v", err)
	}

	bad := map[string]json.RawMessage{
		"empty":           nil,
		"null":            json.RawMessage(`null`),
		"array":           json.RawMessage(`[1,2,3]`),
		"string":          json.RawMessage(`"nexus"`),
		"number":          json.RawMessage(`42`),
		"blank":           json.RawMessage(`{}`),
		"too many fields": json.RawMessage(`{"a":1,"b":1,"c":1,"d":1,"e":1,"f":1,"g":1,"h":1,"i":1,"j":1,"k":1,"l":1,"m":1,"n":1,"o":1,"p":1,"q":1}`),
	}
	for name, raw := range bad {
		if err := validateAppearance(raw); err == nil {
			t.Fatalf("%s: expected an error", name)
		}
	}
}
