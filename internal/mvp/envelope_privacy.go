package mvp

import "regexp"

// Application messages (including saved history) have exactly one wire field.
// Accept ordinary JSON spacing, but no duplicate members or cleartext sidecars.
// This enforces the transport contract only. Only endpoints can authenticate
// the encrypted content. Commit and proposal formats are separate.
var applicationEnvelope = regexp.MustCompile(`^[ \t\r\n]*\{[ \t\r\n]*"ciphertext_hex"[ \t\r\n]*:[ \t\r\n]*"([0-9a-fA-F]{2})+"[ \t\r\n]*\}[ \t\r\n]*$`)
