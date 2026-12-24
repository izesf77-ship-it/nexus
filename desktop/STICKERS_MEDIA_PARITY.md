# Sticker/media parity, Desktop

Reference iOS commit d2e48a66, particularly Core/StickerPacks.swift,
Core/MediaCipher.swift, Core/Media.swift, Features/StickerBuiltIn.swift,
Features/MessageRichText.swift, Features/InlineVideoNote.swift,
and Go internal/mvp/sticker_packs.go.

Desktop implements safe inline rich text (bold, italic, strike, code, HTTP(S)
named/plain links) without HTML injection or network previews. Native shell
opens only after explicit user confirmation with normalized URL; no executable
schemes, embedded credentials, or renderer navigation. Nested/complex Markdown
is not a full CommonMark parser.

Gallery has audio/voice/circles/links filters besides existing photo/video/
files/all; original video/files remain compatibility aggregates. Gallery only
shows confirmed decrypted rows for the current chat, not a reconstruction of
unavailable history. Circle player adds explicit verified download, play/pause,
seek, speed and exclusive playback; hardware playback not tested.

Sticker packs: original 4*8 built-in recipes, actual transparent emoji PNG
(Windows glyph may differ). Local collections create/rename/reorder/edit/delete,
favorites/recent, explicit publish, save from authenticated message, sync.
Published custom bundles use native wire: AES-256-GCM over manifest with the
iOS duplicated nonce prefix; wrapped pack-key is ChaCha20-Poly1305 under HKDF
account seed-derived key, exact salts/AAD, bounded sizes and revision/hash/owner
checks. Per-account separate encrypted storage, raw seed discarded as before,
derived key retained encrypted by OS; existing sessions must re-login once
before account sync. Pack capability/key never in renderer DTO; only the
validated MLS sticker reference and authenticated recipient import use it.
Forwarded stickers now preserve the validated authenticated source pack reference
only inside the destination ciphertext when the user explicitly enables the
separate pack checkbox (off by default); attachment IDs and media keys are
always new. Unpublished, missing, malformed and unrecognized built-in pack
references are omitted. No title-only authorization. This
is an intentional extension over iOS d2e48a66, where forward() re-uploads
sticker pixels without forwarding the pack reference. There is no public link
with embedded capability. Max 25 custom packs cached, 100 images/pack,
512 KiB/image, 5 MiB plaintext image total. Old backend may lack endpoints;
local features remain, publish and sync report actual error. No server
modifications or real account/API operations used.

Tests: standalone desktop/tests/stickers-media.test.cjs verifies wire,
tampering/identity checks, encrypted fake server round trips (including new
device with same synthetic recovery seed) and gallery privacy.
desktop/tests/stickers-media.spec.ts verifies actual production renderer,
no network until bridge consent, markup, gallery, circle controls, built-ins,
favorites and confirmation before actual media send.
Real Android/iOS import and production server availability not tested.

## 0.14 gallery and forwards

The gallery overview follows iOS MediaGalleryView's categorized sections:
three-column photo/video tiles, circles, documents, audio, voice and unique
HTTP(S) URLs. Stickers remain in chat, as on iOS. The new exact documents/video
filters and overview are additive, preserving compatibility for older
all/files/video callers. Photo/video tile click explicitly downloads and
authenticates one attachment before showing a large local viewer with
photo zoom, playback and save. No server thumbnail fetch/remote URL loads,
no replay of consumed MLS history. Cached older history still cannot be
reconstructed; only available verified local media is counted.

Forwarding copies an eligible authenticated pack reference only with the
user's separate opt-in (default off), and only when media.kind is sticker.
Unpublished/missing/invalid refs and unknown built-in catalog entries are
not forwarded. Only a source reference is eligible, never a renderer-provided
capability or a lookup of a different local pack. The target gets a fresh
attachment ID/hash/key/nonce, and its own encrypted application payload.
Tests include malicious input/account/source/target/blocked/deleted checks,
explicit UI opt-in and actual native MLS destination test for Windows CI,
plus the grouped gallery and explicit photo viewer.
